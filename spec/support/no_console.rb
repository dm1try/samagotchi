# frozen_string_literal: true

# Loaded first (ruby -r) by the bin/chi children the suite spawns: their
# stdin, stdout and stderr are pipes already, but IO.console opens the
# controlling terminal itself, so a run from a terminal would wrap at its
# width. No console, as in CI. (The suite's own process stubs it, spec_helper.)
#
# Bundler first, when there is one: from Ruby 4.1 on it is set up after the -r
# files, no longer before them, so io/console here would load Ruby's own copy
# and Bundler would then stop on the version Gemfile.lock names.
require "bundler/setup" if ENV["BUNDLE_GEMFILE"]
require "io/console" # first, or its later require puts the real one back

def IO.console(*) = nil
