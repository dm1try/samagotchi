# frozen_string_literal: true

require "open3"

module Samagotchi
  # A command run in a process group of its own, so a stop reaches what it
  # started too: TERM the group, a grace, then KILL it. Execute, TaskRuntime
  # and ContextFetch spawn and stop their commands here, each with its own
  # grace and its own "has it stopped?" check (the leader gone, the pipes
  # closed, the pid reaped). Bundles call #stop too (docs/plugins.md, Stable
  # for bundles): the mcp bundle's client stops its server here (after
  # closing its stdin).
  module ProcessGroup
    # A group that is gone, or one that isn't ours to signal.
    QUIET = [Errno::ESRCH, Errno::EPERM].freeze
    READ_CHUNK_BYTES = 65_536

    module_function

    # Process.spawn in a new process group, whose id is the pid.
    # @return [Integer] the pid
    def spawn(env, *argv, **) = Process.spawn(env, *argv, pgroup: true, **)

    # Sends +sig+ to every process in the group +pgid+.
    # @param leader [Boolean] when the group can't be signalled, signal the
    #   process +pgid+ alone (a leader that left its group)
    # @param quiet [Array<Class>] the errors that mean there is nothing to
    #   signal; any other is raised
    # @return [Boolean] whether a signal was sent
    def signal(pgid, sig, leader: false, quiet: QUIET)
      check!(pgid)
      Process.kill(sig, -pgid)
      true
    rescue *quiet
      return false unless leader

      begin
        Process.kill(sig, pgid)
        true
      rescue *quiet
        false
      end
    end

    # A pid chi may signal or ask about: an Integer above 1. kill(0) and
    # kill(-1) reach chi's own group and every process of the user, so a
    # pid that isn't one (a broken or edited record) never gets that far.
    def signalable?(pid) = pid.is_a?(Integer) && pid > 1

    # @raise [ArgumentError] unless #signalable?
    def check!(pid)
      raise ArgumentError, "not a process group chi may signal: #{pid.inspect}" unless signalable?(pid)
    end

    # Whether +pid+ runs and leads its own group, as #spawn's process does
    # (not, then, a reused pid in some other group).
    # @param started [String, nil] the start time #start_time read when chi
    #   spawned it: a process that started at another time is one that
    #   reused the pid, even as a group leader. nil checks the group only (a
    #   record from an older chi), and so does a time that can't be read
    #   now (a ps that failed once must not disown a live task).
    # @param start_time [#call] (pid) the reader, #start_time by default
    def leader?(pid, started: nil, start_time: method(:start_time))
      return false unless signalable?(pid) && Process.getpgid(pid) == pid
      return true if started.nil?

      now = start_time.call(pid)
      now.nil? || now == started
    rescue Errno::ESRCH, Errno::EPERM
      false
    end

    # When +pid+'s process started, as an opaque string to compare: the
    # start in clock ticks from /proc/PID/stat on Linux, ps's lstart (to the
    # second, in UTC) elsewhere. nil when it isn't running or can't be read.
    # @return [String, nil]
    def start_time(pid)
      return nil unless signalable?(pid)

      stat = "/proc/#{pid}/stat"
      return proc_start_time(File.read(stat)) if File.exist?(stat)

      out, status = Open3.capture2({ "LC_ALL" => "C", "TZ" => "UTC" }, "ps", "-o", "lstart=", "-p", pid.to_s,
                                   err: File::NULL)
      time = out.strip
      status.success? && !time.empty? ? time : nil
    rescue SystemCallError, IOError
      nil
    end

    # Whether +pid+ is stopped (SIGSTOP, Ctrl-Z; t: under a tracer): ps's
    # state starts with T or t on macOS and Linux alike. Such a process
    # takes no signal but KILL and answers no socket until it is continued.
    # false when it isn't running or ps can't say.
    def stopped?(pid)
      return false unless signalable?(pid)

      out, status = Open3.capture2("ps", "-o", "state=", "-p", pid.to_s, err: File::NULL)
      status.success? && out.lstrip.start_with?("T", "t")
    rescue SystemCallError, IOError
      false
    end

    # Field 22 (starttime); the command name (field 2) may hold spaces and
    # parentheses, so the fields are counted after its last ")".
    def proc_start_time(stat) = stat[/\A.*\)\s(.*)\z/m, 1]&.split&.[](19)

    # Whether +pid+ is still running (or a zombie not reaped yet).
    # @raise [ArgumentError] unless #signalable?
    def alive?(pid)
      check!(pid)
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    # How long #stop waits for +stopped+ after the KILL by default.
    KILL_WAIT_SEC = 1.0

    # TERMs (and CONTs) the group, waits up to +grace+ for +stopped+, then KILLs it and
    # waits up to +kill_wait+ for +stopped+ again (a KILL is delivered, not
    # done, when kill returns).
    #
    # The groups the group's processes started are stopped with it: a
    # descendant that moved to a group of its own (GNU `timeout N cmd`
    # without --foreground calls setpgid) is out of reach of a signal to
    # +pgid+. They are found (#descendant_groups) before the TERM, while the
    # group's processes still run, and again before the KILL; each is
    # signalled too and must be gone as well. One that already lost its
    # parent (reparented to init: a setsid'd `cmd &` whose shell exited) is
    # not found, and so left running.
    # @param stopped [#call] true once it has stopped (default: the leader
    #   is gone)
    # @param wait [#call] (seconds) between two checks (default: a sleep)
    # @param walk [Boolean] also stop the descendants' groups (one ps each
    #   time, ~40 ms on macOS with ~850 processes)
    # @param signal_options [Hash] for #signal (leader:, quiet:)
    # @return [Boolean] true when it stopped within the grace (no KILL sent)
    # @raise [ArgumentError] unless #signalable?
    def stop(pgid, grace:, poll:, stopped: -> { !alive?(pgid) }, wait: ->(seconds) { sleep(seconds) },
             kill_wait: KILL_WAIT_SEC, walk: true, **signal_options)
      check!(pgid)
      # The group's members only: a leader reaped by now may be another process.
      extra = walk ? descendant_groups(pgid) : []
      signal(pgid, "TERM", **signal_options)
      extra.each { |group| signal(group, "TERM") }
      # A stopped process (SIGSTOP, Ctrl-Z) holds the TERM pending, its
      # handler unrun, until it is continued: CONT it after the TERM, so it
      # resumes with the TERM already waiting (a CONT first would let it run
      # unsignalled, to be stopped again) and stops within the grace, not by
      # the KILL. A running process ignores the CONT. Always quiet: a group
      # the TERM already ended may be zombies only by now, which macOS
      # refuses a signal with EPERM.
      signal(pgid, "CONT", **signal_options, quiet: QUIET)
      extra.each { |group| signal(group, "CONT") }
      # +stopped+ is asked until it says true once (it may reap: a second
      # wait on a reaped pid raises ECHILD), then only the extra groups.
      done = false
      all_stopped = -> { (done ||= stopped.call ? true : false) && extra.none? { |group| group_alive?(group) } }
      return true if wait_for(all_stopped, grace, poll, wait)

      extra |= descendant_groups(pgid) if walk
      signal(pgid, "KILL", **signal_options)
      extra.each { |group| signal(group, "KILL") }
      wait_for(all_stopped, kill_wait, poll, wait)
      false
    end

    # Whether any process is still in the group +pgid+.
    def group_alive?(pgid)
      check!(pgid)
      Process.kill(0, -pgid)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    # The process groups, other than +pgid+ and chi's own, of the
    # descendants of the processes in the group +pgid+ (and of the process
    # +pgid+ itself with +leader+: a leader chi started that left its
    # group). Read from one `ps -A -o pid=,ppid=,pgid=`; [] when ps fails.
    # Only members of the group are roots, never the bare pid +pgid+ without
    # +leader+: a reaped leader's pid may name some other process by now.
    # @return [Array<Integer>]
    def descendant_groups(pgid, leader: false)
      rows = process_table
      children = rows.group_by { |_pid, ppid, _group| ppid }
      queue = rows.select { |_pid, _ppid, group| group == pgid }.map(&:first)
      queue << pgid if leader
      seen = {}
      groups = []
      until queue.empty?
        pid = queue.shift
        next if seen[pid]

        seen[pid] = true
        Array(children[pid]).each do |child, _ppid, group|
          groups << group unless group == pgid
          queue << child
        end
      end
      own = Process.getpgrp
      groups.uniq.select { |group| signalable?(group) && group != own }
    end

    # Every process as [pid, ppid, pgid].
    # @return [Array<Array(Integer, Integer, Integer)>]
    def process_table
      out, status = Open3.capture2("ps", "-A", "-o", "pid=,ppid=,pgid=", err: File::NULL)
      return [] unless status.success?

      out.lines.filter_map do |line|
        fields = line.split.map { |field| Integer(field, exception: false) }
        fields if fields.size == 3 && fields.all?
      end
    rescue SystemCallError, IOError
      []
    end

    # Checks +stopped+ every +poll+ until it is true or +seconds+ are over.
    # @return [Boolean] whether it stopped
    def wait_for(stopped, seconds, poll, wait)
      deadline = monotonic + seconds
      until (done = stopped.call) || monotonic >= deadline
        wait.call(poll)
      end
      done ? true : false
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # Reads a pipe in chunks on a thread of its own, so the output read so
    # far survives the pipe being closed under it (or the thread killed).
    class PipeReader
      # @param cap [Integer, nil] the most bytes it keeps
      # @param keep [:head, :tail] past the cap: :head stops reading (and
      #   #over? is true), :tail keeps the last +cap+ bytes
      def initialize(io, cap: nil, keep: :head, chunk: READ_CHUNK_BYTES)
        @io = io
        @buffer = String.new(encoding: Encoding::BINARY)
        @over = false
        # thread-ok: a child's pipe reader, ended by its EOF or a group kill; its PipeReader joins it
        @thread = Thread.new do
          Thread.current.report_on_exception = false
          loop { break unless take(io.readpartial(chunk), cap, keep) }
        rescue IOError # EOFError is one
          nil
        end
      end

      def done? = !@thread.alive?

      # Whether a :head reader stopped at its cap.
      def over? = @over

      # @return [Thread, nil] the thread when it ended within +seconds+
      def wait(seconds) = @thread.join(seconds)

      def kill = @thread.kill

      # Closes the pipe once the thread had +poll+ to end by itself (a
      # reader still blocked gets IOError), then ends the thread, killing it
      # after +grace+. The text is safe to read afterwards.
      def finish(poll:, grace:)
        @thread.join(poll) unless done?
        close_quietly
        @thread.kill unless @thread.join(grace)
      end

      # What it read, in +encoding+ (default: the pipe's).
      def text(encoding = @io.external_encoding || Encoding.default_external)
        @buffer.dup.force_encoding(encoding)
      end

      private

      # @return [Boolean] whether to read on
      def take(chunk, cap, keep)
        if cap && keep == :head && @buffer.bytesize + chunk.bytesize > cap
          @over = true
          return false
        end

        @buffer << chunk
        @buffer = @buffer.byteslice(-cap, cap) if cap && keep == :tail && @buffer.bytesize > cap
        true
      end

      def close_quietly
        @io.close unless @io.closed?
      rescue IOError
        nil
      end
    end
  end
end
