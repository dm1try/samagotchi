# frozen_string_literal: true

require_relative "job"

module Samagotchi
  class RunningNow
    # The processes bundles keep for the session (chi.service with a
    # process=: the mcp bundle's servers). RunningNow lists them beside the
    # jobs, never among them. No stop: the next use starts a server again.
    class Services
      PREFIX = "service:"

      # @param services [#call] → Array<Hash> {id:, bundle:, label:, pid:,
      #   elapsed_ms:} (Engine#running_services)
      def initialize(services:)
        @services = services
      end

      # @return [Array<Job>]
      def jobs
        @services.call.map do |service|
          Job.new(id: "#{PREFIX}#{service[:id]}", backend: :process, actor: service[:bundle], label: service[:label],
                  elapsed_ms: service[:elapsed_ms], pid: service[:pid])
        end
      end
    end
  end
end
