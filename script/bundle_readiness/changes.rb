# frozen_string_literal: true

require "open3"
require_relative "../../lib/samagotchi/git_env"
require_relative "../affected_specs/picker"

module BundleReadiness
  # What main's history says of the bundles. A change is a merge or a direct
  # commit on main (its first-parent line), a release left out.
  class Changes
    class Error < StandardError; end

    BUNDLE = %r{\Alib/samagotchi/bundles/([^/]+)/}
    RELEASE = /\ARelease \d/

    Change = Data.define(:sha, :date, :subject, :files) do
      def bundles = files.filter_map { |file| file[BUNDLE, 1] }.uniq
      def core = files.select { |file| file.start_with?("lib/", "bin/") && !file.match?(BUNDLE) }
      # The files behind the plugin API, what a bundle may rely on: AffectedSpecs::API_FILES, the one list.
      def api = core.select { |file| AffectedSpecs::API_FILES.any? { |glob| File.fnmatch?(glob, file, File::FNM_PATHNAME) } }
    end

    # A change that needed a new chi: it added requires_chi_next to a manifest.
    Need = Data.define(:bundle, :date, :sha)

    # @param root [String] the repo
    # @param since [String] the changes window's first day, "2026-11-12"
    # @param ref [String, nil] main, else origin/main
    def initialize(root:, since:, ref: nil)
      @root = root
      @since = since
      @ref = ref
    end

    # @return [Array<Change>] the window's changes of +bundle+, the newest first
    def of(bundle) = window.select { |change| change.bundles.include?(bundle) }

    # @return [Array<Need>] in all of main's history, the newest first
    def needs(bundle) = all_needs.select { |need| need.bundle == bundle }

    # @param day [String] "2026-12-10"; a window of its own, not +since+
    def needs_since(bundle, day) = needs(bundle).select { |need| need.date >= day }

    private

    def window
      @window ||= log("--since=#{@since}T00:00:00", "--name-only").filter_map do |sha, date, subject, lines|
        Change.new(sha: sha, date: date, subject: subject, files: lines) unless subject.match?(RELEASE)
      end
    end

    def all_needs
      @all_needs ||= log("-p", "-G^requires_chi_next:", "--", "lib/samagotchi/bundles/*/manifest.yml").flat_map do |sha, date, _subject, lines|
        bundle = nil
        lines.filter_map do |line|
          bundle = line.delete_prefix("+++ b/")[BUNDLE, 1] if line.start_with?("+++ ")
          Need.new(bundle: bundle, date: date, sha: sha) if line.start_with?("+requires_chi_next:")
        end
      end
    end

    def ref
      @ref ||= %w[main origin/main].find do |name|
        system(Samagotchi::GitEnv::UNSET, "git", "-C", @root, "rev-parse", "-q", "--verify", name, out: File::NULL)
      end || raise(Error, "no main branch in #{@root}")
    end

    # [sha, day it landed, subject, the lines after it] per commit; a merge is
    # shown against main before it.
    def log(*)
      out, status = Open3.capture2(Samagotchi::GitEnv::UNSET, "git", "-C", @root, "log", "--first-parent", "-m", "--no-renames",
                                   "--format=%x01%h%x00%cs%x00%s", ref, *)
      raise Error, "git log failed in #{@root}" unless status.success?

      out.scrub.split("\x01").drop(1).map do |text|
        head, *lines = text.lines(chomp: true)
        [*head.split("\0", 3), lines.reject(&:empty?)]
      end
    end
  end
end
