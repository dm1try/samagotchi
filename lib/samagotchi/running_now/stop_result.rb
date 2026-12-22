# frozen_string_literal: true

module Samagotchi
  class RunningNow
    # What a source's #stop came to. outcome:
    #
    # :requested     asked for; it ends on its own soon (a turn, a `!cmd`)
    # :stopped       done, the stop ran to its end (+record+: the task's)
    # :not_running   nothing to stop (+record+: the ended task's)
    # :not_found     no such task of this conversation
    # :not_verified  a task chi can't confirm is still its own process:
    #                not signalled (+record+: the task's, nil when unreadable)
    # :turn_mismatch another turn runs than the one named
    # :cancel_failed the turn was already cancelled, or ended meanwhile
    # :failed        an error (+error+: its text)
    # :unavailable   this worker can't stop this kind
    #
    # A route turns it into its own answer (Bridge::StopRoutes).
    StopResult = Data.define(:outcome, :record, :error) do
      def initialize(outcome:, record: nil, error: nil) = super
    end
  end
end
