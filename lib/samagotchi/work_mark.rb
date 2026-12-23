# frozen_string_literal: true

require "fileutils"
require "json"
require_relative "atomic_file"
require_relative "degrade"
require_relative "task_transcript"

module Samagotchi
  # Not at load: SessionRow's own readers load this file, and a part of
  # SessionManager's among them (Tasks reads through SessionManager).
  class RunningNow
    autoload :Tasks, File.expand_path("running_now/tasks", __dir__)
  end

  # Which background tasks of a session go on, as work.json in its folder,
  # for the session lists (SessionRow's running_tasks): nobody asks a worker,
  # and nobody reads a whole conversation for a number. The worker is its one
  # writer (WorkerTaskWakes#mark_work, between turns); the ids and the
  # rule are the status chip's (RunningNow::Tasks.counted).
  #
  #   {"pid": 4711, "tasks": ["20261223093000-9c0d1e2f"]}
  #
  # Ids only: a command line can carry secrets. The pid is the worker that
  # wrote it: only while that one holds the session are its ids the answer.
  # The file stays as the worker leaves, and so do the tasks: a reader then
  # asks which of them go on (.still_running).
  # See docs/internals/background-tasks.md (work.json).
  class WorkMark
    FILE = "work.json"
    # The events after which the conversation may name other tasks: a turn's,
    # and a command's (a `!` line that moved to a task, a !rollback).
    CHANGES = %i[turn_started command_ran].freeze

    # What the file says: the worker that wrote it and the tasks it counted.
    Saved = Data.define(:pid, :ids)

    # @param session_dir [String] the session's folder
    # @return [Saved, nil] nil without a readable file that names a task
    def self.saved(session_dir)
      path = File.join(session_dir, FILE)
      # Most sessions have none, and a list asks for each: no exception then.
      return nil unless File.exist?(path)

      data = JSON.parse(File.read(path))
      ids = data.is_a?(Hash) && data["tasks"].is_a?(Array) ? data["tasks"].grep(String) : []
      ids.empty? ? nil : Saved.new(pid: data["pid"], ids: ids)
    rescue SystemCallError, JSON::ParserError
      nil
    end

    # How many background tasks go on in the session of +session_dir+.
    # @param pid [Integer, nil] the worker that holds the session now
    # @param left [#call] (ids) → the number for the ids a gone worker wrote
    #   (.still_running, or what a caller knows of them)
    # @return [Integer, nil] nil for none
    def self.read(session_dir, pid:, left:)
      found = saved(session_dir)
      return nil unless found

      pid && found.pid == pid ? found.ids.size : left.call(found.ids)
    end

    # How many of the tasks +ids+ go on in the folder +root+, a session's
    # own: one ps per task that may.
    # @return [Integer, nil] nil for none
    def self.still_running(ids, root:) = count(jobs(ids, root: root))

    # @return [Array<RunningNow::Job>] those of +ids+ that may still run
    def self.jobs(ids, root:)
      root.to_s.empty? ? [] : RunningNow::Tasks.new(own_ids: -> { ids }, root: -> { root }).jobs
    end

    # @return [Integer, nil] how many of +jobs+ the chip counts, nil for none
    def self.count(jobs) = RunningNow::Tasks.counted(jobs).size.nonzero?

    # @param session_dir [String]
    # @param messages [#call] → the conversation (Engine#messages_checkpoint)
    def initialize(session_dir:, messages:, pid: Process.pid)
      @session_dir = session_dir
      @messages = messages
      @pid = pid
      @old = true
      @ids = []
      @tasks = RunningNow::Tasks.new(own_ids: -> { @ids })
      @written = self.class.saved(session_dir)
    end

    # The Engine's raw events, under the event log's lock: only a flag.
    def observe(event)
      @old = true if CHANGES.include?(event[:type])
    end

    # Look and write what changed: on the loop's thread, between turns. One
    # ps per task that runs, nothing with none. A failure is logged, keeps
    # the file and looks again next time.
    def tick
      Degrade.call(:worker, "work_mark_failed") { look }
      nil
    end

    private

    def look
      read_ids if @old
      jobs = @ids.empty? ? [] : @tasks.jobs
      # One that ended never runs again; one chi can't tell about now is
      # asked again.
      @ids = raw_ids(jobs)
      write(raw_ids(RunningNow::Tasks.counted(jobs)))
    end

    def read_ids
      # Before the read: a change during it is looked at next time.
      @old = false
      @ids = TaskTranscript.created_ids_in(@messages.call)
    rescue StandardError
      @old = true
      raise
    end

    def raw_ids(jobs) = jobs.map { |job| job.id.delete_prefix(RunningNow::Tasks::PREFIX) }

    def write(ids)
      saved = ids.empty? ? nil : Saved.new(pid: @pid, ids: ids)
      return if saved == @written

      path = File.join(@session_dir, FILE)
      saved ? AtomicFile.write(path, JSON.generate(pid: @pid, tasks: ids)) : FileUtils.rm_f(path)
      @written = saved
    end
  end
end
