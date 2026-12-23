# frozen_string_literal: true

require_relative "running_now"

module Samagotchi
  # /running, what this session is doing now: the list chi web's Running now
  # shows (RunningNow#list, the same rows and words), as text. It only reads,
  # so it answers beside a turn or a `!` command, which is when it is asked.
  class RunningCommand
    NAME = "/running"
    USAGE = "usage: #{NAME}".freeze
    NO_WORKER = "#{NAME} works in a session with a worker".freeze
    NOTHING = "Nothing is running."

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
    # @return [Array(String, Symbol)] the text, and :ok or :error
    def run(args)
      return [USAGE, :error] unless args.to_s.strip.empty?

      running_now = @running.call or return [NO_WORKER, :error]
      # Its own thread answers this and is gone with it.
      list = running_now.list(except: Thread.current)
      jobs = list[:jobs].map { |row| line(row) }
      jobs = [NOTHING] if jobs.empty?
      [[jobs.join("\n"), services(list[:services]), threads(list[:other_threads].size)].compact.join("\n\n"), :ok]
    rescue RunningNow::Unreadable => e
      [e.message, :error]
    end

    private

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
