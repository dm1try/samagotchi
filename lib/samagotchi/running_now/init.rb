# frozen_string_literal: true

require_relative "job"

module Samagotchi
  class RunningNow
    # The bundles' setups that run (chi.init tasks), but the quiet ones. No
    # stop: a setup ends with its session.
    class Init
      PREFIX = "init:"

      # @param tasks [#call] → Array<Hash> {bundle:, id:, label:, elapsed_ms:}
      #   (Engine#running_init_tasks)
      def initialize(tasks:)
        @tasks = tasks
      end

      # @return [Array<Job>]
      def jobs
        @tasks.call.map do |task|
          Job.new(id: "#{PREFIX}#{task[:id]}", backend: :thread, actor: task[:bundle], label: task[:label],
                  elapsed_ms: task[:elapsed_ms])
        end
      end
    end
  end
end
