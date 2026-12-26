# frozen_string_literal: true

require_relative "../log"
require_relative "job"
require_relative "stop_result"

module Samagotchi
  autoload :SessionManager, File.expand_path("../session_manager", __dir__)

  class RunningNow
    # The background tasks this conversation started (task_create, an execute
    # or the user's `!` line handed over at its limit), which outlive the turn that started them.
    class Tasks
      PREFIX = "task:"
      # The states of a task that goes on for sure: what the status chip and
      # the session lists count (.counted). One chi can't tell about is a row
      # in the list, never in a number.
      COUNTED = %i[running stopping].freeze

      # The tasks among +jobs+ that count: the page's runningTaskCount
      # (running_now_model.js) on this side. spec/shared/running_now.json's
      # task_counts pins both.
      # @param jobs [Array<Job>]
      # @return [Array<Job>]
      def self.counted(jobs)
        jobs.select { |job| job.id.start_with?(PREFIX) && COUNTED.include?(job.state) }
      end

      # @param own_ids [#call] → Array<String>, the conversation's task ids
      #   (Bridge#own_task_ids), ended ones too: records in tmp/tasks are
      #   shared by every session in the folder
      # @param root [#call] → String, the folder tmp/tasks is in: the
      #   process's own, where TaskRuntime's stop looks too
      # @param now [#call] → Time
      def initialize(own_ids:, root: -> { Dir.pwd }, now: -> { Time.now })
        @own_ids = own_ids
        @root = root
        @now = now
      end

      # Reads each task's record and asks ps once per live one: call it with
      # no lock held. Never through TaskRuntime.get_record, whose refresh
      # writes records and may stop leftover processes.
      # The folder is asked for only when there is a task to look for: in a
      # deleted one Dir.pwd raises. With tasks that raise stays: their
      # records went with the folder, so nobody knows whether they run.
      # @return [Array<Job>]
      def jobs
        ids = @own_ids.call
        return [] if ids.empty?

        root = @root.call
        ids.filter_map do |id|
          reading = SessionManager::RunningTasks.read_task(id, root: root)
          reading && job(id, reading)
        end
      end

      # Stop the task +id+ (raw) as the user. Answers once it is gone: up to
      # TaskRuntime::STOP_GRACE_SEC. :stopped carries the record as it ended
      # ("stopped", or how it finished if that came first). A task chi can't
      # confirm is still its own (unverified, unreadable) is refused before
      # anything is written or signalled: its pid may be another program's.
      # @return [StopResult]
      def stop(id)
        return StopResult.new(outcome: :not_found) unless @own_ids.call.include?(id)

        # Here, not at load: chi web lists a session's tasks and stops none.
        require_relative "../tools/task_runtime"
        reading = SessionManager::RunningTasks.read_task(id, root: @root.call)
        return StopResult.new(outcome: :not_verified, record: reading.record) if reading && reading.kind != :running

        record, error = Tools::TaskRuntime.get_record(id)
        return StopResult.new(outcome: :not_found, error: error) if error
        return StopResult.new(outcome: :not_running, record: record) unless record.running?

        Log.info(:bridge, "task_stop", task_id: id)
        record, error = Tools::TaskRuntime.stop_task(id, by: "user")
        error ? StopResult.new(outcome: :failed, error: error) : StopResult.new(outcome: :stopped, record: record)
      end

      private

      # Only a verified task gets a stop and its pid: an unverified pid may be
      # another program's by now.
      def job(id, reading)
        record = reading.record
        known = reading.kind == :running
        command = record&.command.to_s
        Job.new(id: "#{PREFIX}#{id}", backend: :process, actor: record&.from_shell? ? "client" : "model",
                label: command.strip.empty? ? "task #{SessionManager::RunningTasks.short_task(id)}" : command,
                state: state(known, record), elapsed_ms: record && Job.elapsed_ms(record.started_at, now: @now.call),
                stop: known, pid: known ? record.pid : nil, unreadable: record.nil?)
      end

      def state(known, record)
        return :unknown unless known

        record.stop_requested_by ? :stopping : :running
      end
    end
  end
end
