# frozen_string_literal: true

require_relative "degrade"
require_relative "running_now/job"
require_relative "running_now/stop_result"
require_relative "running_now/tasks"
require_relative "running_now/words"
require_relative "task_transcript"

module Samagotchi
  # What a session is doing right now, whole: every source's jobs as the rows
  # a page and a terminal draw (Words.row; spec/shared/running_now.json is the
  # contract), the names of chi's own threads, and one stop for all kinds.
  # The Bridge builds it (#running_now) for GET running, POST running/stop
  # and /running; .saved answers for a session with no worker.
  # See docs/internals/bridge.md (Running now).
  class RunningNow
    # A step is drawn once it has run longer than this: most end at once.
    STEP_SHOWN_AFTER_MS = 2000

    # A source couldn't be read and nothing else runs: an empty list would
    # say "nothing is running", which nobody knows.
    class Unreadable < StandardError
      def initialize(message = "could not read what is running") = super
    end

    # What a source's stop came to, as the one answer for every kind.
    STOP_OUTCOMES = {
      requested: :requested, stopped: :requested,
      not_running: :not_running, not_found: :not_running, turn_mismatch: :not_running, cancel_failed: :not_running,
      unavailable: :not_stoppable, not_verified: :not_stoppable,
      failed: :failed
    }.freeze
    private_constant :STOP_OUTCOMES

    # The tasks a session with no worker left running, read from disk as
    # they are: no stop, nothing started or written. No services: those end
    # with their worker.
    # @param session [Session] loaded with its messages
    # @return [Hash] as #list
    def self.saved(session, now: -> { Time.now })
      root = session.working_directory.to_s
      return { jobs: [], services: [], other_threads: [] } if root.empty?

      ids = TaskTranscript.created_ids_in(session.messages)
      jobs = Tasks.new(own_ids: -> { ids }, root: -> { root }, now: now).jobs
      { jobs: jobs.map { |job| Words.row(job, jobs: jobs, live: false) }, services: [], other_threads: [] }
    end

    # @param sources [Hash{Symbol => #jobs, #stop}] by the prefix of their
    #   ids, in the list's order: turn:, command:, task:, init: (no #stop)
    # @param services [Services, #jobs] the bundles' long-lived processes: a
    #   list of its own, not counted
    # @param threads [Threads]
    def initialize(sources:, services:, threads:)
      @sources = sources
      @services = services
      @threads = threads
    end

    # Only reads; asks ps once per live task, so never call it with a lock
    # held. A source that raises gives no rows (logged), the rest stay.
    # @param except [Thread, nil] a reader's own thread, left out of the names
    # @return [Hash] {jobs: [rows], services: [rows], other_threads: [names]}
    # @raise [Unreadable] when one raised and no other has a job, whatever
    #   services run
    def list(except: nil)
      read = @sources.map { |kind, source| read_source(kind, source) }
      jobs = read.compact.flatten(1)
      raise Unreadable if jobs.empty? && read.any?(&:nil?)

      shown = jobs.reject { |job| job.parent && !step_shown?(job, jobs) }
      services = read_source(:service, @services) || []
      { jobs: shown.map { |job| Words.row(job, jobs: jobs) },
        services: services.map { |job| Words.row(job, jobs: services) },
        other_threads: @threads.names(shown: jobs.map(&:id), except: except) }
    end

    # Stop the job +id+ (a row's) as the user.
    # @return [StopResult] :requested, :not_running (ended meanwhile, another
    #   turn runs, or not this conversation's), :not_stoppable or :failed
    def stop(id)
      kind, raw = id.to_s.split(":", 2)
      return StopResult.new(outcome: :not_stoppable) if raw.to_s.empty?

      result = case kind
               # Always the row's own id: with none, whichever turn runs by
               # then would be cancelled.
               when "turn" then @sources[:turn].stop(raw, reason: :user)
               when "command" then @sources[:command].stop(raw)
               when "task" then @sources[:task].stop(raw)
               else StopResult.new(outcome: :unavailable)
               end
      result.with(outcome: STOP_OUTCOMES.fetch(result.outcome))
    end

    private

    # @return [Array<Job>, nil] nil when it raised
    def read_source(kind, source)
      Degrade.call(:bridge, "running_now_source_failed", source: kind) { source.jobs }
    end

    # Not the call that is the turn's wait (the turn's line says it), nor one
    # that asked something: it goes on once it is answered.
    def step_shown?(step, jobs)
      asked = jobs.find { |job| job.id == step.parent }&.waits_for.to_s
      return false if step.waits_for || asked == "answer" || asked.start_with?("relay:")

      !step.elapsed_ms.nil? && step.elapsed_ms > STEP_SHOWN_AFTER_MS
    end
  end
end
