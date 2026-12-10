# frozen_string_literal: true

require_relative "steer_cut"

module Samagotchi
  # The words a /cut's answer shows (SteerCut#cut_for_steer's outcome):
  # cutting now, once the thinking passes the model's cut wait (the run's
  # cut_after; the global steer.cut_after when the worker didn't say), or
  # cutting is off. Both TUIs and chi send --cut print the same words.
  module SteerCutNote
    NOW = "(cut in now)"
    WAITS = "(cuts in once the thinking passes %d s)"
    OFF = "(cutting is off; goes in at the next step)"

    # @param outcome [Symbol] SteerCut#cut_for_steer's answer: :now, :waits or :off
    # @param after [Integer, nil] the run's cut wait (the model's own
    #   SteerCutAfter): the seconds a :waits waits for; the global
    #   steer.cut_after when not given.
    # @return [String] the dim line to show for a /cut
    def self.for(outcome, after = nil)
      case outcome
      when :now then NOW
      when :waits then format(WAITS, after || SteerCut.cut_after)
      else OFF
      end
    end
  end
end
