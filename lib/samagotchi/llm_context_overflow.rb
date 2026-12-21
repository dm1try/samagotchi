# frozen_string_literal: true

module Samagotchi
  # One loop's pending context-overflow flag: the last turn failed on a
  # context overflow (the error's #context_overflow?, as
  # LLM::FailedTurn#keeps_work? reads it), so the next request applies
  # everything staged, under every rule (LLMContextApply). Each loop keeps
  # its own; a request spends the flag, staged or not.
  class LLMContextOverflow
    def initialize = @pending = false

    def note!(error)
      @pending = true if error.respond_to?(:context_overflow?) && error.context_overflow?
    end

    # The flag for an apply call, spending it on a request only (a turn end
    # or the warm-up's copy don't spend it); nil for those, so the apply
    # keeps its own default.
    def for_apply(moment:, warmup: false)
      return if warmup || !(moment.nil? || moment == :request)

      pending = @pending
      @pending = false
      pending
    end
  end
end
