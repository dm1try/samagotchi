# frozen_string_literal: true

require "fileutils"
require "rbconfig"
require "samagotchi/background_thread"

# The suite's leftover-thread report (spec_helper's around hook;
# docs/testing.md, "Waiting and time", rule 3): the threads an example
# started that are still alive after it and its after hooks, one line per
# such example in tmp/thread_leftovers<TEST_ENV_NUMBER>.log (one file per
# parallel_rspec process). It reports and never fails, joins, kills or waits:
# the common path is two Thread.list calls. script/affected-specs --run reads
# the files into one hint.
module SpecThreadLeftovers
  DIR = File.expand_path("../../tmp", __dir__)
  # Ruby's own and the gems' lazy threads (Timeout's, WEBrick's), and the
  # Process::Waiter threads of Open3 and Process.detach: not a spec's.
  NOISE_DIRS = [RbConfig::CONFIG["rubylibdir"], *Gem.path].compact.map { |dir| File.join(File.expand_path(dir), "") }.uniq.freeze

  module_function

  def path = File.join(DIR, "thread_leftovers#{ENV["TEST_ENV_NUMBER"]}.log")

  def clear = FileUtils.rm_f(path)

  # The threads alive now that +before+ (a Thread.list) didn't have, minus
  # the noise.
  def left(before) = (Thread.list - before).reject { |thread| noise?(thread) }

  def noise?(thread)
    return false if Samagotchi::BackgroundThread.info(thread)
    return true if thread.is_a?(Process::Waiter)

    site = Samagotchi::BackgroundThread::INSPECT_SITE.match(thread.inspect)
    site ? NOISE_DIRS.any? { |dir| site[:path].start_with?(dir) } : false
  end

  # "<example location>\t<group> x<count>, …", keyed as
  # BackgroundThread.snapshot keys its groups.
  def line(location, threads)
    groups = threads.map { |thread| Samagotchi::BackgroundThread.group_key(thread) }.tally
    "#{location}\t#{groups.sort_by { |group, count| [-count, group] }.map { |group, count| "#{group} x#{count}" }.join(", ")}"
  end

  # Appends the example's line when it left threads; a failure to report is
  # a warning, never the example's.
  def report(location, before)
    threads = left(before)
    return if threads.empty?

    FileUtils.mkdir_p(DIR)
    File.write(path, "#{line(location, threads)}\n", mode: "a")
  rescue StandardError => e
    warn "thread leftovers: not recorded (#{e.class}: #{e.message})"
  end
end
