# frozen_string_literal: true

require_relative "empty_answer_retry"

module Samagotchi
  # A session's pending context-overflow flag: the last request didn't fit
  # the window, so the next ones apply everything staged, under every rule
  # (LLMContextApply), until one succeeds. Two things set it: a turn that
  # failed on a context overflow (#note!, the error's #context_overflow?,
  # as LLM::FailedTurn#keeps_work? reads it), and a reply a full window cut
  # short (#succeeded!). The kernel owns it and ChatLoop uses the same one:
  # a chat turn's forget_outputs applies through the kernel, and a success
  # on either loop clears it (a /model switch moves a session between them).
  #
  # While the window is truly full every reply sets it again, so each small
  # stub may go in on its own request, a near-full re-read each. That is
  # right there: the alternative is a session stuck on cut replies.
  class LLMContextOverflow
    # The :generation_retrying event's +reason+ when a too long request is
    # asked again, trimmed (LLMContextPass#after_overflow); the UIs word it,
    # and a participant is told no other reason (Web::ParticipantView).
    REASON = "context_overflow"

    def initialize = @pending = false

    def note!(error)
      @pending = true if error.respond_to?(:context_overflow?) && error.context_overflow?
    end

    # The flag for an apply call at a request; it stays set, as that
    # request may still fail, be stopped or be cut (#succeeded! clears it).
    # nil at a turn end and for the warm-up's copy, so the apply keeps its
    # own default.
    def for_apply(moment: nil, warmup: false, **)
      return if warmup || !(moment.nil? || moment == :request)

      @pending
    end

    # A request came back with a reply (a malformed or empty one too: the
    # server took the prompt): the flag goes, unless the reply says the
    # window is full: a length stop with the context full
    # (EmptyAnswerRetry.context_full?, so not one an output cap cut), or
    # +exceeded+, the provider's own word for it.
    # @param usage [Hash, nil] the reply's own counts ({total_tokens:,
    #   context_window_tokens:}; the server's window wins over +window+)
    # @param window [ContextWindow::Resolved, nil] the request's
    def succeeded!(finish_reason, usage, window, exceeded: false)
      window_tokens = usage&.dig(:context_window_tokens) || window&.tokens
      @pending = exceeded ||
                 (finish_reason.to_s == "length" && EmptyAnswerRetry.context_full?(usage&.dig(:total_tokens), window_tokens))
    end
  end
end
