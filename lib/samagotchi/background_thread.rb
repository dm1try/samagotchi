# frozen_string_literal: true

require "json"
require_relative "log"

module Samagotchi
  # One way to start a thread that outlives the method starting it, so the
  # process can say which threads it has, of what kind, since when, and where
  # each one is (docs/internals/threads.md). It **observes and never
  # supervises**: no stops, no restarts, no rescue-and-continue. What a site
  # did around its thread (its rescues and log events, its stop flag, wake
  # queue, join timeouts and kills) stays with the site.
  #
  #   thread = BackgroundThread.start("session-hub", area: :web, kind: :loop) { run_loop }
  #   BackgroundThread.list(name: "session-hub")  # => [thread] while it lives
  #   BackgroundThread.snapshot                   # => every thread of the process, grouped
  #
  # The mark is a thread variable on the Thread itself and #list filters
  # Thread.list: no registry, no lock (it works in a Signal.trap handler and
  # under a site's own mutex), nothing to prune, and a forked child sees only
  # its own threads. A thread that lives and dies inside one method call (a
  # child's pipe reader, a per-call watchdog, a fan-out joined before
  # returning) stays a plain Thread.new tagged `# thread-ok: why`
  # (Samagotchi/RawThread).
  module BackgroundThread
    KINDS = %i[loop one_shot].freeze
    KEY = :samagotchi_background
    # started_at: monotonic seconds.
    Info = Data.define(:name, :kind, :area, :started_at)
    # A raw thread's creation site in Thread#inspect:
    # "#<Thread:0x…[@name] /path/file.rb:12 sleep>".
    INSPECT_SITE = /\s(?<path>\S+):(?<line>\d+)\s+\S+>\z/
    LIB_ROOT = File.expand_path("..", __dir__)

    module_function

    # Thread.new { block }, with the mark, the name, and the priority and
    # report_on_exception when given all set before it returns: a caller (or
    # a spec) that reads them right after start sees them, whether or not
    # the thread has run yet. A ThreadError from Thread.new propagates as is.
    #
    # kind: :loop — a block that returns writes INFO `loop_ended`, one that
    # raises writes ERROR `loop_died` (Log.exception) and raises on. A loop's
    # SystemExit is logged the same way, then raised on; a SignalException or
    # Thread#kill writes nothing. A one-shot writes nothing: its caller gets
    # its error from value/join.
    # @return [Thread]
    def start(name, area:, kind:, report_on_exception: nil, priority: nil, &block)
      raise ArgumentError, "BackgroundThread.start needs a block" unless block
      raise ArgumentError, "unknown thread kind #{kind.inspect} (#{KINDS.join(", ")})" unless KINDS.include?(kind)
      # Outside strict mode Log drops a record with an unknown tag silently:
      # every record the thread writes would go missing.
      raise ArgumentError, "unknown log area #{area.inspect} (LogLine::TAGS)" unless LogLine::TAGS.include?(area.to_s)

      name = name.to_s
      thread = Thread.new { run(name, kind, area, block) } # thread-ok: the helper's own spawn
      thread.thread_variable_set(KEY, Info.new(name: name, kind: kind, area: area, started_at: monotonic))
      thread.name = name
      thread.priority = priority unless priority.nil?
      thread.report_on_exception = report_on_exception unless report_on_exception.nil?
      thread
    end

    # The thread's mark, or nil for a thread not started here.
    # @return [Info, nil]
    def info(thread) = thread.thread_variable_get(KEY)

    # The live marked threads, with +name+ only those of exactly that name.
    # @return [Array<Thread>]
    def list(name: nil)
      Thread.list.select do |thread|
        mark = info(thread)
        mark && thread.alive? && (name.nil? || mark.name == name)
      end
    end

    # Joins the live marked threads named +name+ (not the calling one), for
    # up to +timeout+ s in all. A thread that died of an exception raises it
    # here, as Thread#join does.
    # @return [Array<Thread>] the ones still alive at the deadline
    def join(name, timeout:)
      deadline = monotonic + timeout
      threads = list(name: name).reject { |thread| thread == Thread.current }
      threads.each { |thread| thread.join([deadline - monotonic, 0].max) }
      threads.select(&:alive?)
    end

    # Log the marked threads still running at a site's exit. Best-effort:
    # diagnostics must not hold up process or UI teardown.
    def log_left(area)
      threads = list.reject { |thread| thread == Thread.current || info(thread).name.start_with?("signal:") }
      return if threads.empty?

      names_and_kinds = threads.map do |thread|
        mark = info(thread)
        [mark.name, mark.kind.to_s]
      end.sort
      Log.info(area, "threads_left", names: names_and_kinds.map(&:first), kinds: names_and_kinds.map(&:last))
    rescue StandardError # degrade-ok: exit diagnostics must never delay teardown
      nil
    end

    # Every thread of the process (raw ones too: WEBrick's, a Bridge
    # connection's, a pipe reader), grouped by #group_key, the biggest group
    # first. For debugging, never on a hot path: each thread's backtrace is
    # read (+frames+ of them; 0 reads none).
    # @return [Hash] { total:, groups: [{ group:, count:, kinds:, threads: [...] }] }
    def snapshot(now: monotonic, frames: 3)
      threads = Thread.list
      groups = threads.group_by { |thread| group_key(thread) }.map do |group, members|
        rows = members.map { |thread| row(thread, now, frames) }
        { group: group, count: members.size, kinds: rows.map { |row| row[:kind] }.tally, threads: rows }
      end
      { total: threads.size, groups: groups.sort_by { |group| [-group[:count], group[:group]] } }
    end

    # Write one JSON-payload record and return the snapshot it represents.
    # When the full snapshot would exceed Log's payload limit, retain each
    # group's count and first thread only so the record stays readable.
    def log_snapshot(area, event, frames: 3, **fields)
      result = snapshot(frames: frames)
      payload = JSON.generate(result)
      if payload.bytesize > Log::MAX_PAYLOAD_BYTES
        compact = result.merge(groups: result[:groups].map { |group| group.merge(threads: group[:threads].first(1)) })
        payload = JSON.generate(compact)
      end
      Log.info(area, event, payload: payload, **fields)
      result
    end

    # A thread's group: its name's prefix before ":" ("audience:toy" is
    # "audience"), else its creation site as "path:line" (a Bridge connection
    # thread: "bridge/accept_loop.rb:<line>", made in AcceptLoop#accept_loop),
    # else "main" for the main thread and "unknown" for one with neither. The
    # spec suite's leftover-thread report keys threads the same way.
    # @return [String]
    def group_key(thread)
      name = thread.name.to_s
      return name.split(":", 2).first unless name.empty?
      return "main" if thread == Thread.main

      creation_site(thread) || "unknown"
    end

    # "path:line" where a thread was created, read from Thread#inspect; a
    # path under lib/samagotchi is relative to it, any other is its basename.
    # @return [String, nil]
    def creation_site(thread)
      match = INSPECT_SITE.match(thread.inspect)
      match && "#{short_path(match[:path])}:#{match[:line]}"
    end

    def row(thread, now, frames)
      mark = info(thread)
      row = { name: thread.name, status: thread.status || "dead", kind: mark ? mark.kind : :raw }
      if mark
        row[:area] = mark.area
        row[:age_s] = (now - mark.started_at).round(1)
      end
      row[:frames] = top_frames(thread, frames) if frames.positive?
      row
    end

    def top_frames(thread, frames)
      Array(thread.backtrace_locations(0, frames)).map { |location| "#{short_path(location.path.to_s)}:#{location.lineno}" }
    end

    def short_path(path)
      prefix = "#{LIB_ROOT}/samagotchi/"
      path.start_with?(prefix) ? path.delete_prefix(prefix) : File.basename(path)
    end

    # The thread's body: the native name set from inside (macOS names a
    # thread only from itself), then the block, and for a loop one record of
    # how it ended.
    def run(name, kind, area, block)
      Thread.current.name = name
      result = block.call
      Log.info(area, "loop_ended", thread: name) if kind == :loop
      result
    rescue SystemExit => e
      Log.exception(area, "loop_died", e, thread: name) if kind == :loop
      raise
    rescue SignalException
      raise
    rescue Exception => e # rubocop:disable Lint/RescueException -- a loop's death of any kind is recorded, then raised on
      Log.exception(area, "loop_died", e, thread: name) if kind == :loop
      raise
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    private_class_method :run, :row, :top_frames, :short_path, :monotonic
  end
end
