# frozen_string_literal: true

require "etc"
require "tempfile"
require_relative "spec_map/map"

# How parallel_rspec spreads the Ruby suite: how many processes, and which
# spec files go together.
module SpecProcesses
  # Processes for the full suite when nobody says: one per core, 16 at most.
  # Measured on a 36-core Mac (12 fast cores, 2026-12-24), files balanced by
  # time: 16 -> 85 s, 24 -> 87 s, 36 (parallel_rspec's own default, one per
  # core) -> 116 s. The browser tests' count is in spec/e2e/playwright.config.js.
  MOST = 16

  module_function

  # The -n of parallel_rspec for the full suite; none when
  # PARALLEL_TEST_PROCESSORS says it (parallel_rspec reads it).
  # @return [Array<String>]
  def full_suite(env: ENV, cores: Etc.nprocessors)
    return [] unless env["PARALLEL_TEST_PROCESSORS"].to_s.empty?

    ["-n", [cores, MOST].min.to_s]
  end

  # Yields parallel_rspec's arguments that balance its groups by the seconds
  # +map+ (SpecMap, the whole clone's) recorded per spec file. Without them it
  # reads the checkout's own tmp/parallel_runtime_rspec.log, which a new
  # worktree lacks, and then it groups by file size: at 16 processes the
  # slowest group has 235 recorded s, against 162. Only a hint: a file the map
  # lacks counts as an average one, one that is gone is ignored, and with
  # under two thirds of the files known the groups go by size. No map: no
  # argument, as before.
  # @yield [Array<String>] valid during the block
  # @return what the block returns
  def balanced(map)
    return yield([]) unless map

    Tempfile.create("spec-times-") do |file|
      map.spec_paths.each { |spec| file.puts("#{spec}:#{map.seconds(spec)}") }
      file.close
      yield(["--runtime-log", file.path])
    end
  end
end
