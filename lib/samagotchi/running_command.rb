# frozen_string_literal: true

require_relative "running_now"

module Samagotchi
  # /running, what this session is doing now: the list chi web's Running now
  # shows (RunningNow#list, the same rows and words), as text. It answers
  # beside a turn or a `!` command, which is when it is asked. `stop PID` ends
  # the background task the list prints with that pid; Ctrl-C ends the turn
  # and the `!` command, which have none.
  class RunningCommand
    NAME = "/running"
    USAGE = "usage: #{NAME} [stop PID]".freeze
    NO_WORKER = "#{NAME} works in a session with a worker".freeze
    NOTHING = "Nothing is running."
    NOT_YOURS = "Only you can stop it: type it yourself."
    STOP = /\Astop\s+([1-9]\d*)\z/
    private_constant :STOP

    # The label's column with its indent, and the time's.
    LABEL_COLUMN = 28
    TIME_COLUMN = 11
    private_constant :LABEL_COLUMN, :TIME_COLUMN

    # @param running [#call] → the worker's RunningNow (Bridge#running_now),
    #   nil without one (a one-shot run)
    def initialize(running:)
      @running = running
    end

    # @param args [String] what follows /running
    # @param yours [Boolean] the user's own line, never an agent's
    #   (Worker::CommandQueuePart#yours?): only such a line stops one
    # @return [Array(String, Symbol)] the text, and :ok or :error
    def run(args, yours: false)
      args = args.to_s.strip
      pid = args[STOP, 1]
      return [USAGE, :error] unless args.empty? || pid

      running_now = @running.call or return [NO_WORKER, :error]
      return stop(running_now, pid.to_i, yours: yours) if pid

      # Its own thread answers this and is gone with it.
      list = running_now.list(except: Thread.current)
      jobs = list[:jobs].map { |row| line(row) }
      jobs = [NOTHING] if jobs.empty?
      [[jobs.join("\n"), services(list[:services]), threads(list[:other_threads].size)].compact.join("\n\n"), :ok]
    rescue RunningNow::Unreadable => e
      [e.message, :error]
    end

    private

    # The list has a task's pid only once chi has confirmed it, and the
    # source confirms it again before it signals.
    def stop(running_now, pid, yours:)
      return [NOT_YOURS, :error] unless yours

      row = running_now.list[:jobs].find { |job| job[:pid] == pid && job[:id].start_with?(RunningNow::Tasks::PREFIX) }
      return ["No background task with pid #{pid}.", :error] unless row

      result = running_now.stop(row[:id])
      case result.outcome
      when :requested then ["Stopped: #{row[:label]}", :ok]
      when :not_running then ["It has already ended.", :ok]
      else ["Not stopped: #{result.error || "chi can't tell if that process is still this task"}", :error]
      end
    end

    def line(row)
      label = "#{row[:parent] ? "    " : "  "}#{row[:label]}"
      # One column stays free, so a long time never touches a cut label.
      label = "#{label[0, LABEL_COLUMN - 2].rstrip}…" if label.length >= LABEL_COLUMN
      time = RunningNow::Words.time(row[:elapsed_ms]).rjust(TIME_COLUMN)
      detail = [row[:detail], ("pid #{row[:pid]}" if row[:pid])].compact.join(", ")
      "#{label.ljust(LABEL_COLUMN)}#{time}   #{detail}".rstrip
    end

    def services(rows)
      ["  Services", *rows.map { |row| line(row) }].join("\n") if rows.any?
    end

    def threads(count)
      "  #{count} other chi thread#{"s" unless count == 1}" if count.positive?
    end
  end
end
