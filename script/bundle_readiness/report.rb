# frozen_string_literal: true

require "yaml"
require_relative "../../lib/samagotchi/testing/boundary"
require_relative "changes"
require_relative "names"

module BundleReadiness
  # The rows of script/bundle-readiness and their verdict: docs/testing.md,
  # "When a bundle may leave".
  class Report
    # How far back the changes go, and how long a need of a new chi keeps a bundle.
    WEEKS = 6
    NEED_WEEKS = 2
    # The bundles a chi command can't do without, and which.
    NEEDED = {
      "system" => "every chi needs it",
      "guardrails" => "chi bundle try needs it",
      "cost-cap" => "chi bundle try needs it",
      "participants" => "chi share needs it"
    }.freeze
    HEADER = ["bundle", "new chi", "exceptions", "core files", "core specs", "changes", "verdict"].freeze

    # @param now [Time] the window's end
    def initialize(root:, now: Time.now, exceptions: Samagotchi::Testing::Boundary::EXCEPTIONS)
      @root = root
      @exceptions = exceptions
      @manifests = Dir.glob("lib/samagotchi/bundles/*/manifest.yml", base: root).sort.to_h do |file|
        [file[Changes::BUNDLE, 1], YAML.safe_load_file(File.join(root, file))]
      end
      day = ->(weeks) { (now - (weeks * 7 * 86_400)).strftime("%Y-%m-%d") }
      @need_day = day.call(NEED_WEEKS)
      @changes = Changes.new(root: root, since: day.call(WEEKS))
      @names = Names.new(root: root)
    end

    def names = @manifests.keys

    def table(names = self.names)
      rows = [HEADER, *names.map { |name| row(name) }]
      widths = HEADER.each_index.map { |i| rows.map { |row| row[i].length }.max }
      rows.map { |row| row.each_with_index.map { |cell, i| cell.ljust(widths[i]) }.join("  ").rstrip }.join("\n")
    end

    # Why +name+ stays, [] when it may leave.
    # @return [Array<String>]
    def stays(name)
      code, specs = exceptions(name)
      [
        fixed(name),
        ("needed a new chi" if @changes.needs_since(name, @need_day).any?),
        ("exceptions" if (code + specs).any?),
        ("core files name it" if @names.core_files(name)&.any?),
        ("core specs load it" if @names.core_specs(name).any?)
      ].compact
    end

    # The row, then what its numbers count.
    def detail(name)
      code, specs = exceptions(name)
      changes = @changes.of(name).map do |change|
        with = change.api.any? ? "API " : ("core" if change.core.any?)
        "#{change.date} #{change.sha} #{with.to_s.ljust(4)} #{change.subject[0, 110]}"
      end
      parts = { "needed a new chi" => @changes.needs(name).map { |need| "#{need.date} #{need.sha}" },
                "exceptions in its code" => code, "exceptions in its specs" => specs,
                "core files that name it" => @names.core_files(name) || [], "core specs that load it" => @names.core_specs(name),
                "changes in #{WEEKS} weeks (API: with a file of the plugin API; core: with other core code)" => changes }
      [table([name]), *parts.reject { |_, lines| lines.empty? }.map { |title, lines| "\n#{title}:\n#{lines.map { |line| "  #{line}" }.join("\n")}" }].join("\n")
    end

    private

    def row(name)
      needs = @changes.needs(name)
      changes = @changes.of(name)
      [name, needs.empty? ? "never" : "#{needs.first.date}, #{@changes.needs_since(name, @need_day).size}", exceptions(name).map(&:size).join(" / "),
       @names.core_files(name)&.size&.to_s || "-", @names.core_specs(name).size.to_s,
       [changes.size, changes.count { |change| change.core.any? }, changes.count { |change| change.api.any? }].join(" / "), verdict(name, changes)]
    end

    def verdict(name, changes)
      why = stays(name)
      notes = [("quiet" if changes.empty?), ("in dev" if member?("dev", name))].compact
      [why.empty? ? "may leave, once its changes are read" : "stays: #{why.join(", ")}", *notes.map { |note| "(#{note})" }].join(" ")
    end

    # What no change of its own ends: a profile, core's safety set, a command's need.
    def fixed(name)
      return "a profile" if Array(@manifests[name]["includes"]).any?

      member?("core", name) ? "in the core profile" : NEEDED[name]
    end

    def member?(profile, name) = Array(@manifests.dig(profile, "includes")).include?(name)

    # Its Boundary exceptions: [in its code, only in its specs].
    def exceptions(name)
      @exceptions.fetch(name, {}).partition { |_, why| !why.start_with?("spec: ") }.map { |list| list.map(&:first) }
    end
  end
end
