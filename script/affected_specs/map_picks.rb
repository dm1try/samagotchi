# frozen_string_literal: true

require_relative "changed_defs"
require_relative "picker"
require_relative "../spec_map/map"

module AffectedSpecs
  # The spec map's answer for one changed Ruby code file. kind:
  # - :unknown, the map has no method of the file (no map, constants only,
  #   a new file, a script that is not Ruby);
  # - :nothing, no changed line holds code, on either side;
  # - :answered, every changed code line, on both sides, is inside a def
  #   the map knows (+names+; +labels+: name => "Class#name");
  # - :whole_file, a changed code line outside every def, a def the map
  #   lacks, a load-time method, a deleted file, or no Prism (+why+).
  # +volatile+: the changed methods whose executing specs differed between
  # two recordings.
  Verdict = Data.define(:path, :kind, :names, :labels, :why, :volatile)

  # What Picks#list returns: the Ruby picks to show, in order; +more+, the
  # name picks beyond the cap; +executing+, how many of them the map picked.
  Listing = Data.define(:ruby, :more, :executing)

  # The specs that execute a change, from the recorded spec map
  # (script/spec-map), beside Picker's name matches: a verdict per changed
  # Ruby code file, then the spec files the map says ran the changed
  # methods (or any method of a whole file). Picker sees none of it.
  class MapPicks
    # Above this many recorded seconds --run goes parallel.
    PARALLEL_SECONDS = 15

    attr_reader :map

    # +files+: the changed paths; the Ruby code files outside the bundles
    # are judged. +tree+ answers read, read_base, changed_sides, spec_files.
    def initialize(map:, tree:, files:)
      @map = map
      @tree = tree
      @files = files.select { |path| Picker.ruby_code?(path) && !path.start_with?("lib/samagotchi/bundles/") }
    end

    def verdicts = @verdicts ||= @files.map { |path| judge(path) }

    # The map's picks, required, each with the first changed method or file
    # that names it; only spec files the tree has.
    def picks
      @picks ||= begin
        specs = @tree.spec_files.to_h { |path| [path, true] }
        found = {}
        verdicts.each do |verdict|
          each_pick(verdict) do |spec, reason|
            found[spec] ||= Pick.new(path: spec, reason: reason, required: true) if specs.key?(spec)
          end
        end
        found.values
      end
    end

    # The list to show: the changed specs; the map's picks named after a
    # changed file; the other map picks, cheapest recorded first; the other
    # required picks (the always rules); then Picker's list as without a
    # map: its first +cap+ picks (the always picks not counted), minus the
    # ones already listed.
    def list(picker_ruby, cap)
      changed = picker_ruby.select { |pick| pick.reason == "changed" }
      named = picker_ruby.select { |pick| pick.reason.start_with?("named after ") }.to_h { |pick| [pick.path, true] }
      first, rest = picks.partition { |pick| named.key?(pick.path) }
      rest = rest.sort_by { |pick| [seconds(pick.path), pick.path] }
      always = picker_ruby.select { |pick| pick.required && pick.reason != "changed" }
      listed = {}
      [changed, first, rest, always].each { |group| group.each { |pick| listed[pick.path] ||= pick } }
      by_name = picker_ruby - always
      shown = cap ? by_name.first(cap) : by_name
      shown.each { |pick| listed[pick.path] ||= pick }
      more = (by_name - shown).count { |pick| !listed.key?(pick.path) }
      executing = picks.count { |pick| listed[pick.path].equal?(pick) }
      Listing.new(ruby: listed.values, more: more, executing: executing)
    end

    # A spec's recorded seconds; one for a spec without a row.
    def seconds(spec) = @map.seconds(spec) || 1.0

    # The whole suite's recorded seconds.
    def suite_seconds = @map.spec_paths.sum { |spec| @map.seconds(spec).to_f }

    # Notes for --why: a changed method of the floor, whose callers are not picked.
    def notes
      verdicts.flat_map do |verdict|
        verdict.names.select { |name| @map.floor?(verdict.path, name) }.map do |name|
          "floor: #{verdict.labels[name]} (#{verdict.path}) runs in nearly every spec file " \
            "(spec_helper's hooks): its callers are not picked, the full run covers it"
        end
      end
    end

    private

    def each_pick(verdict)
      case verdict.kind
      when :answered
        names = verdict.names.reject { |name| @map.floor?(verdict.path, name) }
        @map.specs_for_each(verdict.path, names).each do |name, specs|
          specs.each { |spec| yield spec, "executes #{verdict.labels[name]} (#{verdict.path})" }
        end
      when :whole_file
        @map.specs_for_file(verdict.path).each { |spec| yield spec, "executes #{verdict.path} (#{verdict.why})" }
      end
    end

    def judge(path)
      return verdict(path, :unknown, why: "no spec map") unless @map
      return verdict(path, :unknown, why: "the map has no method of it") unless @map.knows_file?(path)
      return verdict(path, :whole_file, why: "deleted") if @tree.read(path).nil?
      return verdict(path, :whole_file, why: "no prism >= #{ChangedDefs::MIN_PRISM}") unless ChangedDefs.available?

      sides = @tree.changed_sides(path)
      old_source = @tree.read_base(path).to_s
      new_source = @tree.read(path).to_s
      old_code = code(old_source, sides[:old])
      new_code = code(new_source, sides[:new])
      return verdict(path, :nothing, why: "no code line changed") if old_code.empty? && new_code.empty?

      old = ChangedDefs.split(old_source, old_code)
      new = ChangedDefs.split(new_source, new_code)
      labels = old.labels.merge(new.labels)
      volatile = labels.keys.select { |name| @map.volatile?(path, name) }.map { |name| labels[name] }
      return verdict(path, :whole_file, why: "code outside a method changed", volatile: volatile) if old.outside || new.outside

      lacking = labels.keys.reject { |name| @map.knows?(path, name) }
      return verdict(path, :whole_file, why: "#{labels[lacking.first]} is not in the map", volatile: volatile) if lacking.any?

      loading = labels.keys.find { |name| @map.load_time?(path, name) }
      return verdict(path, :whole_file, why: "#{labels[loading]} ran at load", volatile: volatile) if loading

      verdict(path, :answered, names: labels.keys, labels: labels, volatile: volatile)
    end

    # The changed +lines+ of one side that hold code.
    def code(source, lines)
      return [] if lines.empty?

      code = ChangedDefs.code_lines(source)
      lines.select { |line| code.include?(line) }
    end

    def verdict(path, kind, names: [], labels: {}, why: nil, volatile: [])
      Verdict.new(path: path, kind: kind, names: names, labels: labels, why: why, volatile: volatile)
    end
  end
end
