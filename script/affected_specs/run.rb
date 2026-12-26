# frozen_string_literal: true

require "tempfile"
require "timeout"
require_relative "map_picks"
require_relative "page_tests"
require_relative "thread_leftovers"
require_relative "../spec_map/recording"
require_relative "../spec_processes"

module AffectedSpecs
  # A synchronous command runner that also owns its child process groups. The
  # affected run starts two commands in threads; stop_all is its Ctrl-C seam.
  class ProcessShell
    def initialize
      @pids = {}
      @lock = Mutex.new
    end

    def call(env, *argv, chdir:, out: nil, err: nil)
      options = { chdir: chdir, pgroup: true }
      options[:out] = out if out
      options[:err] = err if err
      pid = Process.spawn(env, *argv, **options)
      @lock.synchronize { @pids[pid] = true }
      _, status = Process.wait2(pid)
      status.success?
    rescue Errno::ECHILD
      false
    rescue SystemCallError => e
      warn "can't start #{argv.join(" ")}: #{e.message}"
      false
    ensure
      @lock.synchronize { @pids.delete(pid) } if pid
    end

    def stop_all
      pids = @lock.synchronize { @pids.keys }
      pids.each do |pid|
        signal("TERM", pid)
        Timeout.timeout(2) { reap(pid) }
      rescue Timeout::Error
        signal("KILL", pid)
        reap(pid)
      end
    end

    private

    def reap(pid)
      Process.wait(pid)
    rescue Errno::ECHILD
      nil
    end

    def signal(type, pid)
      Process.kill(type, -pid)
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end
  end

  # `script/affected-specs --run`: the picked Ruby specs, the most focused
  # first, with the page tests beside them, and one last line that says green
  # or RED. Every part runs to its end, whatever the others say.
  class Run
    # +files+: the Ruby specs, best first; +changed+: the changed paths;
    # +page_tests+: a PageTests or nil; +map_file+: the clone's map, which
    # gets rows for the green specs it has none for, nil to write none;
    # +shell+: ProcessShell or a stand-in.
    def initialize(root:, files:, changed:, page_tests:, map_picks:, map_file:, jobs:, err:, shell:, env: ENV, out: $stdout)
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
      @out = out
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
      @shell.stop_all if @shell.respond_to?(:stop_all)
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
      return run_batch(first, parallel: false) if rest.empty?

      # One allowed process cannot run two batches at once; keep the cap rather
      # than starting a second one. Otherwise the first batch uses one slot and
      # the rest gets the remaining workers.
      return run_sequentially(first, rest) if @jobs == 1

      run_together(first, rest)
    end

    def run_sequentially(first, rest)
      green = run_batch(first, parallel: false)
      say("RED already, see above; running the other #{rest.size} spec files") unless green
      run_batch(rest, parallel: true, processes: 1) && green
    end

    # Start both batches now, but keep their output separate: the first batch's
    # result is printed before the rest's, whenever it finishes.
    def run_together(first, rest)
      first_log = Tempfile.create("affected-first-")
      rest_log = Tempfile.create("affected-rest-")
      threads = [
        Thread.new { run_batch(first, parallel: false, log: first_log) },
        Thread.new { run_batch(rest, parallel: true, log: rest_log, processes: @jobs - 1) }
      ]
      first_green = threads[0].value
      print_log(first_log)
      say("RED already, see above; running the other #{rest.size} spec files") unless first_green
      rest_green = threads[1].value
      print_log(rest_log)
      first_green && rest_green
    ensure
      @shell.stop_all if @shell.respond_to?(:stop_all)
      threads&.each do |thread|
        thread.kill if thread.alive?
        thread.join rescue nil
      end
      [first_log, rest_log].each do |log|
        next unless log

        log.close
        File.delete(log.path)
      end
    end

    def print_log(log)
      @out.write(File.read(log.path))
      @out.flush
    end

    # Up to PARALLEL_SECONDS recorded seconds, or without a map: all in one
    # rspec. Above: that much of the list's best in one rspec, beside the rest
    # in parallel; the first batch's output is still printed first.
    def batches
      return [@files, []] unless @map_picks && @files.sum { |file| @map_picks.seconds(file) } > MapPicks::PARALLEL_SECONDS

      left = MapPicks::PARALLEL_SECONDS
      @files.partition { |file| (left - @map_picks.seconds(file)).then { |after| after >= 0 && (left = after) } }
    end

    def run_batch(files, parallel:, log: nil, processes: @jobs)
      return true if files.empty?

      wanted = @map_file ? files.select { |file| wants_row?(file) } : []
      return run_files({}, files, parallel, log:, processes:) if wanted.empty?

      SpecMap::Recording.parts(@root) do |dir|
        green = run_files(SpecMap::Recording.env(dir, root: @root, env: @env), files, parallel, log:, processes:)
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
    def run_files(env, files, parallel, log: nil, processes: @jobs)
      options = { chdir: @root }
      if log
        options[:out] = log.path
        options[:err] = %i[child out]
      end
      return @shell.call(env, "bundle", "exec", "rspec", *files, **options) == true unless parallel

      SpecProcesses.balanced(@map_picks.map) do |balance|
        @shell.call(env, "bundle", "exec", "parallel_rspec", "-n", processes.to_s, *balance, "-o", "--format progress",
                    *files, **options) == true
      end
    end
  end
end
