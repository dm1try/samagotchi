# frozen_string_literal: true

require_relative "map_picks"
require_relative "page_tests"
require_relative "thread_leftovers"
require_relative "../spec_map/recording"
require_relative "../spec_processes"

module AffectedSpecs
  # `script/affected-specs --run`: the picked Ruby specs, the most focused
  # first, with the page tests beside them, and one last line that says green
  # or RED. Every part runs to its end, whatever the others say.
  class Run
    # +files+: the Ruby specs, best first; +changed+: the changed paths;
    # +page_tests+: a PageTests or nil; +map_file+: the clone's map, which
    # gets rows for the green specs it has none for, nil to write none;
    # +shell+: Kernel#system or a stand-in.
    def initialize(root:, files:, changed:, page_tests:, map_picks:, map_file:, jobs:, err:, shell:, env: ENV)
      @root = root
      @files = files
      @changed = changed
      @page_tests = page_tests
      @map_picks = map_picks
      @map_file = map_file unless SpecMap::Recording.inside?(env)
      @jobs = jobs
      @err = err
      @shell = shell
      @env = env
    end

    # @return [Integer] 0 when every part is green, else 1
    def call
      leftovers = ThreadLeftovers.new(@root)
      leftovers.clear
      @page_tests&.start
      red = run_specs ? [] : ["Ruby specs"]
      leftovers.hint&.then { |hint| say(hint) }
      pages = @page_tests&.finish
      if pages && !pages.green
        red << "page tests"
        @err.puts pages.failures
      end
      say(red.empty? ? "green: #{parts(pages)}" : "RED: #{red.join(" and ")} failed, see above (ran #{parts(pages)})")
      red.empty? ? 0 : 1
    ensure
      @page_tests&.close
    end

    private

    def say(text) = @err.puts("affected-specs: #{text}")

    def parts(pages)
      specs = "#{@files.size} spec file#{"s" unless @files.size == 1}" if @files.any?
      [specs, ("all page tests#{" (#{pages.count})" if pages.count}" if pages)].compact.join(", ")
    end

    # Whether all were green.
    def run_specs
      return true if @files.empty?

      first, rest = batches
      green = run_batch(first, parallel: false)
      return green if rest.empty?

      say("RED already, see above; running the other #{rest.size} spec files") unless green
      run_batch(rest, parallel: true) && green
    end

    # Up to PARALLEL_SECONDS recorded seconds, or without a map: all in one
    # rspec. Above: that much of the list's best in one rspec first, so a
    # break there shows after a few seconds, then the rest in parallel.
    def batches
      return [@files, []] unless @map_picks && @files.sum { |file| @map_picks.seconds(file) } > MapPicks::PARALLEL_SECONDS

      left = MapPicks::PARALLEL_SECONDS
      @files.partition { |file| (left - @map_picks.seconds(file)).then { |after| after >= 0 && (left = after) } }
    end

    def run_batch(files, parallel:)
      return true if files.empty?

      wanted = @map_file ? files.select { |file| wants_row?(file) } : []
      return run_files({}, files, parallel) if wanted.empty?

      SpecMap::Recording.parts(@root) do |dir|
        green = run_files(SpecMap::Recording.env(dir, root: @root, env: @env), files, parallel)
        add_rows(dir, wanted) if green
        green
      end
    end

    # A spec without a row, or a changed one whose row an earlier --run wrote
    # (a new spec still being written).
    def wants_row?(file)
      map = @map_picks.map
      !map.row?(file) || (map.by_run?(file) && @changed.include?(file))
    end

    # The rows are a gain for the next runs: a failure here is said, never red.
    def add_rows(dir, wanted)
      added = SpecMap.add_rows(@map_file, SpecMap.merge(dir), wanted)
      say("the spec map got the rows of #{added.join(", ")}") if added.any?
    rescue SpecMap::Refused, SystemCallError, JSON::ParserError => e
      say("no row added to the spec map: #{e.message}")
    end

    # parallel_rspec gets a --format on its command line: that replaces
    # .rspec_parallel's formatters, its two loggers included, so
    # tmp/parallel_runtime_rspec.log and tmp/parallel_failures.log stay as
    # the last full run left them (parallel_tests 5.9.0; a plain
    # `parallel_rspec FILES` rewrites the runtime log with only these files).
    # The map's seconds balance the groups.
    def run_files(env, files, parallel)
      return @shell.call(env, "bundle", "exec", "rspec", *files, chdir: @root) == true unless parallel

      SpecProcesses.balanced(@map_picks.map) do |balance|
        @shell.call(env, "bundle", "exec", "parallel_rspec", "-n", @jobs.to_s, *balance, "-o", "--format progress", *files, chdir: @root) == true
      end
    end
  end
end
