# frozen_string_literal: true

require "tmpdir"
require_relative "../../lib/samagotchi/process_group"

# `rake release:check`'s steps: a heading and a time for each, and the
# commands that run at the same time.
module ReleaseSteps
  class Error < StandardError; end

  STOP_GRACE_SEC = 5
  POLL_SEC = 0.05

  module_function

  # Prints the heading, runs the block, prints how long it took (also when it
  # failed).
  def step(name, out: $stdout)
    started = Samagotchi::ProcessGroup.monotonic
    out.puts "\n== #{name}"
    yield
  ensure
    out.puts "#{name}: #{seconds_since(started)}"
  end

  # Runs one command, its output shown as it comes.
  # @raise [Error] when it failed or can't start
  def run!(name, argv, out: $stdout)
    out.puts argv.join(" ")
    run({ name => argv }) { nil }
  end

  # Runs the commands at the same time, each to its end whatever the others
  # do. A command's output is kept and printed whole when it ends.
  # @param commands [Hash{String => Array<String>}] argv by name
  # @raise [Error] names every one that failed or can't start
  def run_together!(commands, out: $stdout)
    Dir.mktmpdir("samagotchi-release-steps-") do |tmp|
      logs = commands.keys.each_with_index.to_h { |name, i| [name, File.join(tmp, "#{i}.log")] }
      run(commands, logs) do |name, result, time|
        out.puts "\n== #{name}"
        text = File.exist?(logs[name]) ? File.read(logs[name]) : ""
        out.puts text unless text.empty?
        out.puts "#{name}: #{result || "OK"}, #{time}"
      end
    end
  end

  # Each command is in a process group of its own, so an interrupted check
  # (Ctrl-C, TERM) stops all they started.
  # @yield [name, result, time] each command as it ends; result is nil when
  #   it passed, else what went wrong
  def run(commands, logs = {})
    started = Samagotchi::ProcessGroup.monotonic
    running = {}
    failed = {}
    ended = lambda do |name, result|
      failed[name] = result if result
      yield name, result, seconds_since(started)
    end
    commands.each do |name, argv|
      output = logs[name] ? { %i[out err] => logs[name] } : {}
      running[name] = Samagotchi::ProcessGroup.spawn({}, *argv, in: File::NULL, **output)
    rescue SystemCallError => e
      ended.call(name, "can't start: #{e.message}")
    end
    until running.empty?
      running.each do |name, pid|
        status = Process.wait2(pid, Process::WNOHANG)&.last or next
        running.delete(name)
        ended.call(name, failure(status))
      end
      sleep(POLL_SEC) unless running.empty?
    end
    raise Error, failed.map { |name, result| "#{name}: #{result}" }.join("\n  ") unless failed.empty?
  ensure
    running&.each_value { |pid| stop(pid) }
  end

  # @return [String, nil] nil when the command passed
  def failure(status)
    return if status.success?

    "failed (#{status.signaled? ? "signal #{status.termsig}" : "exit #{status.exitstatus}"})"
  end

  def stop(pid)
    reaped = false
    gone = -> { (reaped ||= Process.wait(pid, Process::WNOHANG)) && !Samagotchi::ProcessGroup.group_alive?(pid) }
    Samagotchi::ProcessGroup.stop(pid, grace: STOP_GRACE_SEC, poll: POLL_SEC, stopped: gone)
  end

  def seconds_since(started) = format("%.1f s", Samagotchi::ProcessGroup.monotonic - started)
end
