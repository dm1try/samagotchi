# frozen_string_literal: true

require "etc"

# How many processes the full Ruby suite runs in when nobody says: one per
# core, 16 at most. Measured on a 36-core Mac (12 fast cores, 2026-12-24):
# 12 -> 141 s, 16 -> 85 s, 24 -> 87 s, 36 (parallel_rspec's own default,
# one per core) -> 116 s. The browser tests' count is in
# spec/e2e/playwright.config.js.
module SpecProcesses
  MOST = 16

  module_function

  # The -n of parallel_rspec for the full suite; none when
  # PARALLEL_TEST_PROCESSORS says it (parallel_rspec reads it).
  # @return [Array<String>]
  def full_suite(env: ENV, cores: Etc.nprocessors)
    return [] unless env["PARALLEL_TEST_PROCESSORS"].to_s.empty?

    ["-n", [cores, MOST].min.to_s]
  end
end
