# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"

# The spec map: which lib, bin and script methods each spec file ran in a
# recorded full run (`script/spec-map record`). The one reader and writer of
# tmp/spec_map.json in the main checkout (one file per clone; every worktree
# reads it):
#
#   { "version": 1, "sha", "dirty", "recorded_at", "ruby", "platform",
#     "examples", "failures",
#     "methods": ["lib/samagotchi/schedules.rb#late?", …],
#     "specs": { "spec/schedules_spec.rb": { "t": 2.99, "m": [0, 17] }, … },
#     "load": [3, 9], "volatile": [5] }
#
# A row with "by_run": true is not from the recording: `script/affected-specs
# --run` added it (.add_rows) for a spec file the map had none for.
#
# A method key is "<path from the repo root>#<def name>" (no class: defs of
# one name in one file share it). `load`: methods that ran while the spec
# files loaded, in no spec file's row. `volatile`: methods whose executing
# spec files differed between two recordings of one tree. Plain Ruby, no
# Bundler. See docs/testing.md.
class SpecMap
  VERSION = 1
  FILE = "tmp/spec_map.json"

  # A recording that must not become a map: a runner part without its end
  # (a killed runner), no runner part at all.
  class Refused < StandardError; end

  # The main checkout of the clone +root+ is in (a worktree's too), as
  # script/worktree finds it; nil outside git.
  def self.main_checkout(root)
    out, status = Open3.capture2("git", "-C", root.to_s, "rev-parse", "--path-format=absolute", "--git-common-dir",
                                 err: File::NULL)
    status.success? ? File.dirname(out.chomp) : nil
  end

  # The map file of the clone +root+ is in.
  def self.path(root)
    main = main_checkout(root)
    main && File.join(main, FILE)
  end

  # The clone's map, read from its main checkout (never the current folder):
  # nil when absent, unreadable or of another version.
  def self.load(root)
    file = path(root)
    file && read(file)
  end

  # The map at +file+; nil when absent, unreadable or of another version.
  def self.read(file)
    data = JSON.parse(File.read(file))
    data.is_a?(Hash) && data["version"] == VERSION ? new(data) : nil
  rescue SystemCallError, JSON::ParserError
    nil
  end

  # The rows of a recording's part files in +dir+ (see script/spec_map/rspec.rb
  # and child.rb) as a map's data, without the stamp fields record adds:
  # { "methods", "specs", "load", "examples", "failures", "runners",
  #   "children", "dropped" }. Rows are unioned per spec file (several
  # top-level groups, several runners, child parts); a child part naming no
  # spec file of the run is dropped. Raises Refused for a lost runner.
  def self.merge(dir)
    runners = Dir.glob(File.join(dir, "runner-*.jsonl"))
    raise Refused, "no runner part in #{dir}: the suite never started" if runners.empty?

    rows = Hash.new { |hash, spec| hash[spec] = { t: 0.0, m: Set.new } }
    load = Set.new
    examples = failures = 0
    runners.each do |part|
      ended = false
      File.foreach(part) do |raw|
        record = JSON.parse(raw)
        if record["spec"]
          rows[record["spec"]][:t] += record["t"].to_f
          rows[record["spec"]][:m].merge(record["m"])
        elsif record["load"]
          load.merge(record["load"])
        elsif record["end"]
          ended = true
          examples += record["examples"].to_i
          failures += record["failures"].to_i
        end
      end
      raise Refused, "runner part #{File.basename(part)} has no end: a runner was lost" unless ended
    end

    children = dropped = 0
    Dir.glob(File.join(dir, "child-*.json")).each do |part|
      record = begin
        JSON.parse(File.read(part))
      rescue JSON::ParserError
        nil
      end
      spec = record && record["spec"]
      if spec && rows.key?(spec)
        rows[spec][:m].merge(record["m"])
        children += 1
      else
        dropped += 1
      end
    end

    index = {}
    id = ->(key) { index[key] ||= index.size }
    specs = rows.keys.sort.to_h { |spec| [spec, { "t" => rows[spec][:t].round(2), "m" => rows[spec][:m].map(&id).sort }] }
    load_ids = load.map(&id).sort
    { "methods" => index.keys, "specs" => specs, "load" => load_ids, "floor" => floor_of(specs), "examples" => examples,
      "failures" => failures, "runners" => runners.size, "children" => children, "dropped" => dropped }
  end

  # Share of the spec files above which a method is the floor.
  FLOOR = 0.98

  # The floor: the method ids at least FLOOR of the rows have (spec_helper's
  # hooks run them in every example), sorted. Small suites (under 50 rows)
  # have none.
  def self.floor_of(specs)
    return [] if specs.size < 50

    counts = Hash.new(0)
    specs.each_value { |row| row["m"].each { |id| counts[id] += 1 } }
    counts.select { |_, count| count >= specs.size * FLOOR }.keys.sort
  end

  # The methods whose executing spec files differ between two maps (a
  # method only one of them has counts), as keys.
  # A spec file whose row a --run added in either counts in neither: that is
  # another tree, not another run order.
  def self.volatile_between(one, other)
    added = (one.spec_paths + other.spec_paths).select { |spec| one.by_run?(spec) || other.by_run?(spec) }
    mine = one.specs_by_key(except: added)
    theirs = other.specs_by_key(except: added)
    (mine.keys | theirs.keys).reject { |key| mine.fetch(key, []) == theirs.fetch(key, []) }
  end

  # Yields with the lock on the map +file+ every writer takes (several
  # worktrees write one map): what is read in the block is still there when it
  # writes. The kernel frees it when a process dies; readers need none, a
  # write replaces the file whole (#write).
  def self.locked(file)
    FileUtils.mkdir_p(File.dirname(file))
    File.open("#{file}.lock", File::RDWR | File::CREAT, 0o644) do |lock|
      lock.flock(File::LOCK_EX)
      yield
    end
  end

  # Adds the rows of +specs+ from +data+ (.merge's, of a green run) to the map
  # at +file+, as it is now. No map there: nothing.
  # @return [Array<String>] the spec files that got a row
  def self.add_rows(file, data, specs)
    locked(file) do
      map = read(file)
      added = map ? map.add_rows(data, specs) : []
      map.write(file) if added.any?
      added
    end
  end

  attr_reader :data

  def initialize(data)
    @data = data
  end

  def sha = @data["sha"]
  def dirty? = @data["dirty"] == true
  def failures = @data["failures"].to_i
  def examples = @data["examples"].to_i
  def recorded_at = @data["recorded_at"]
  def method_keys = @data.fetch("methods", [])
  def spec_paths = rows.keys

  # Clean and green: a recording volatile can be computed against.
  def clean_green? = !dirty? && failures.zero? && @data.fetch("exit", 0).zero?

  # The spec files that executed one of +names+ of +file+, sorted.
  def specs_for(file, names)
    ids = names.filter_map { |name| key_ids["#{file}##{name}"] }
    specs_with(ids)
  end

  # { name => the spec files that executed it, sorted } for +names+ of
  # +file+, in one pass over the rows.
  def specs_for_each(file, names)
    ids = names.to_h { |name| [key_ids["#{file}##{name}"], name] }
    ids.delete(nil)
    found = names.to_h { |name| [name, []] }
    return found if ids.empty?

    rows.keys.sort.each do |spec|
      rows[spec]["m"].each { |id| (name = ids[id]) && (found[name] << spec) }
    end
    found.transform_values(&:uniq)
  end

  # The spec files that executed any method of +file+, sorted.
  # The floor's methods (#floor?) leave a file's other callers out of it.
  def specs_for_file(file) = specs_with(file_ids.fetch(file, []).reject { |id| floor_ids.include?(id) })

  # { method key => its executing spec files, sorted } for every method a
  # row has (one pass over the rows), without the spec files +except+.
  def specs_by_key(except: [])
    by_id = Hash.new { |hash, id| hash[id] = [] }
    (rows.keys - except).sort.each { |spec| rows[spec]["m"].each { |id| by_id[id] << spec } }
    by_id.to_h { |id, specs| [method_keys[id], specs] }
  end

  # Whether the map has a method of +file+.
  def knows_file?(file) = file_ids.key?(file)

  # Whether the map has the method +name+ of +file+.
  def knows?(file, name) = key_ids.key?("#{file}##{name}")

  # Whether +name+ of +file+ ran while the spec files loaded.
  def load_time?(file, name) = id_in?(file, name, "load")

  # Whether +name+ of +file+ is the floor: a method nearly every spec file
  # runs (spec_helper's hooks), which says nothing about who depends on it.
  def floor?(file, name) = id_in?(file, name, "floor")

  # Whether +name+ of +file+ had different executing spec files in two recordings.
  def volatile?(file, name) = id_in?(file, name, "volatile")

  def row?(spec) = rows.key?(spec)

  # Whether +spec+'s row was added by a --run, not by the recording.
  def by_run?(spec) = rows.dig(spec, "by_run") == true

  # The seconds +spec+ took in the recording run; nil without a row.
  def seconds(spec) = rows.dig(spec, "t")

  # The methods +spec+ executed, as keys, sorted.
  def methods_of(spec) = rows.fetch(spec, {}).fetch("m", []).map { |id| method_keys[id] }.sort

  # Fills this new map's volatile list from +old+, the map it replaces:
  # computed between the two when both recorded one commit clean and green,
  # else the old list carried over (the keys this map still has).
  # Returns [count, "computed" or "carried over"].
  def fill_volatile(old)
    keys, how = if old && old.sha == sha && old.clean_green? && clean_green?
                  [SpecMap.volatile_between(old, self), "computed"]
                else
                  [old ? old.data.fetch("volatile", []).filter_map { |id| old.method_keys[id] } : [], "carried over"]
                end
    @data["volatile"] = keys.filter_map { |key| key_ids[key] }.sort
    @lists = nil
    [@data["volatile"].size, how]
  end

  # Adds a row for each of +specs+ that +data+ (.merge's) has one for; a
  # recording's row stays. A method the map lacks is left out when it has
  # others of that file: known, the method would be answered by these specs
  # alone, while the recording's specs may run it too; unknown, a change to it
  # picks all who run the file. So a row only ever adds picks.
  # @return [Array<String>] the spec files that got a row
  def add_rows(data, specs)
    known = file_ids.keys.to_set
    added = specs.select { |spec| data["specs"].key?(spec) && (!row?(spec) || by_run?(spec)) }
    added.each do |spec|
      row = data["specs"][spec]
      ids = row["m"].filter_map do |id|
        key = data["methods"][id]
        next key_ids[key] if key_ids.key?(key) || known.include?(key.split("#", 2).first)

        method_keys << key
        key_ids[key] = method_keys.size - 1
      end
      rows[spec] = { "t" => row["t"], "m" => ids.sort, "by_run" => true }
    end
    @file_ids = nil
    added
  end

  # Writes the map to +file+ atomically: a crash leaves the old one.
  def write(file)
    dir = File.dirname(file)
    FileUtils.mkdir_p(dir)
    tmp = "#{file}.#{Process.pid}.tmp"
    File.write(tmp, JSON.generate(@data))
    File.rename(tmp, file)
  ensure
    FileUtils.rm_f(tmp) if tmp
  end

  private

  def rows = @data.fetch("specs", {})
  def key_ids = @key_ids ||= method_keys.each_with_index.to_h

  def file_ids
    @file_ids ||= method_keys.each_with_index.each_with_object({}) do |(key, id), files|
      (files[key.split("#", 2).first] ||= []) << id
    end
  end

  def floor_ids = (@lists ||= {})["floor"] ||= @data.fetch("floor", []).to_set

  def id_in?(file, name, list)
    id = key_ids["#{file}##{name}"] or return false

    ((@lists ||= {})[list] ||= @data.fetch(list, []).to_set).include?(id)
  end

  def specs_with(ids)
    return [] if ids.empty?

    wanted = ids.to_set
    rows.select { |_, row| row["m"].any? { |id| wanted.include?(id) } }.keys.sort
  end
end
