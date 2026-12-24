# frozen_string_literal: true

require "open3"
require_relative "../helper_launch"
require_relative "../this_chi"
require_relative "../version"

module Samagotchi
  class UpdateCommand
    # The desktop helper's part of chi update: what the desktop bundle's own
    # refresh did (`chi bundle run desktop refresh`, a process of its own on
    # this chi: the bundle may be newer than what this process loaded), told
    # from its exit status and its last line. The app itself is read here, so
    # one with no bundle to refresh it is named.
    class HelperRefresh
      # +to+ is the version a rebuild brings.
      Result = Data.define(:from, :to, :status, :failed) do
        def initialize(status:, from: nil, to: nil, failed: false) = super
      end

      REBUILD = /\A(?:updated|would update)\b/
      # The two commands' error lines; the child may warn of the config first.
      ERROR = /\A(chi desktop|chi bundle run): /

      # @param helper [HelperLaunch]
      # @param home [ChiHome::Record, nil] the chi home the child boots
      # @param child [#call] argv → [stdout, stderr, success]
      def initialize(helper, home: nil, child: nil)
        @helper = helper
        @home = home
        @child = child || method(:spawn)
      end

      # @param coming [Boolean] a dry run whose bundle rows would install the bundle
      # @return [Result]
      def run(dry_run: false, register: true, coming: false)
        return Result.new(status: "not installed") unless @helper.installed?

        from = @helper.app_version
        unless HelperLaunch.bundle_installed?
          return Result.new(from: from, status: coming ? "checked once its bundle is installed" : "comes with the desktop bundle now: chi bundle install desktop")
        end

        problem = @helper.launch_problem
        words = [*("--dry-run" if dry_run), *("--no-register" unless register)]
        out, err, ok = @child.call([*ThisChi.current(home: @home).argv, "bundle", "run", HelperLaunch::BUNDLE, "refresh", *words])
        ok ? done(from, out) : failed(from, err, problem)
      end

      private

      def done(from, out)
        status = lines(out).last || "up to date"
        Result.new(from: from, to: (VERSION if status.match?(REBUILD)), status: status)
      end

      # A build that failed was for this chi; a Ruby that is gone, or a bundle
      # that can't run, brought nothing.
      def failed(from, err, problem)
        lines = lines(err)
        line = lines.find { |text| text.match?(ERROR) } || lines.last || "chi bundle run desktop failed"
        built = !problem && line.start_with?("chi desktop: ")
        Result.new(from: from, to: (VERSION if built), status: "failed (#{line.sub(ERROR, "")})", failed: true)
      end

      def lines(text) = text.scrub.lines.map(&:strip).reject(&:empty?)

      def spawn(argv)
        out, err, status = Open3.capture3(*argv, stdin_data: "")
        [out, err, status.success?]
      rescue SystemCallError => e
        ["", e.message, false]
      end
    end
  end
end
