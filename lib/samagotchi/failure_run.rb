# frozen_string_literal: true

require_relative "log"

module Samagotchi
  class FailureRun
    def initialize(area:, event:)
      @area = area
      @event = event
      @failures = 0
    end

    def failed!(error)
      @failures += 1
      if @failures == 1
        yield error
      else
        Log.debug(@area, @event, error: error.class.name, msg: error.message.to_s[0, 500])
      end
    end

    def ok!
      return if @failures.zero?

      failures = @failures
      @failures = 0
      Log.info(@area, "#{@event}_recovered", failures: failures)
    end
  end
end
