# frozen_string_literal: true

require_relative "context_status"
require_relative "llm_context_apply"
require_relative "llm_context_overflow"

module Samagotchi
  # What both loops do with a run's conversation before each request:
  # measure what it sends, apply the edits the apply rule lets through
  # (LLMContextApply), measure again when some were, and say how full the
  # window is (ContextStatus). One per run. It knows no model and no HTTP:
  # the loop measures its own request (the block), and gives its own
  # #apply_llm_context!.
  #
  # A request that still wouldn't fit the model's window, or is at the
  # budget where the user chose that, is cut (LLMContextCut): old tool
  # outputs go as short pointers.
  #
  # And after a request the host refused as too long (#after_overflow): the
  # waiting edits all go in and the request is cut, so the loop can ask the
  # same step once more instead of failing the turn and its work.
  class LLMContextPass
    # One measure of the request about to be sent: its text's chars, its
    # images' estimated tokens, and the native loop's prompt, images and
    # sent entries (nil for the chat loop, which builds its messages later).
    Measure = Data.define(:chars, :image_tokens, :prompt, :images, :sent) do
      def initialize(prompt: nil, images: nil, sent: nil, **fields) = super
    end

    # @param conversation [Array<Hash>] the run's
    # @param context [ContextStatus] the run's
    # @param overflow [LLMContextOverflow] the session's flag
    # @param emit [#call] takes the stream events (the ✂ row, :context_status)
    # @param apply [#call] the loop's #apply_llm_context! → LLMContextApply::Outcome
    # @param cut [LLMContextCut::Trigger, nil] chi's own cut (ToolHost
    #   #llm_context_cut); nil: off
    def initialize(conversation, context, overflow:, emit:, apply:, cut: nil)
      @conversation = conversation
      @context = context
      @overflow = overflow
      @emit = emit
      @apply = apply
      @cut = cut
      # The last request's estimated tokens and its real window, for a cut
      # after its refusal.
      @size = 0
      @window = nil
    end

    # Before a request. The size is taken before the apply, so hard_edge
    # estimates the prompt about to be sent; the status counts what the
    # view sends after it. A rise that asks the model for a change puts its
    # line on the tail (the prompt cache keeps its prefix). A +window+ that
    # isn't known (nil) leaves out the status and the line. +line+: false
    # for a request asked again, whose line is on the tail already.
    # @yieldreturn [Measure] the request as the conversation is now
    # @return [Measure] the request to send
    def prepare(iteration:, window:, line: true)
      measured = yield
      outcome = @apply.call(@conversation, context: @context, emit: @emit, prompt_chars: measured.chars, window: window,
                                           image_tokens: measured.image_tokens)
      measured = yield if outcome.applied?
      measured = yield if line && cut_before?(measured, window, iteration)
      return measured unless window

      event = @context.observe(measured.chars, iteration_index: iteration - 1, window: window, image_tokens: measured.image_tokens,
                                              line: line)
      @emit.call({ type: :context_status, iteration: iteration, **event }) if event
      guidance = @context.take_guidance
      return measured unless guidance

      @conversation << guidance
      yield
    end

    # The step's request failed with +error+. A context overflow applies
    # every waiting edit, under every rule (the flag it sets), cuts, and says the
    # step starts over: what it streamed so far is void. How much it frees
    # doesn't matter: a refused request makes no answer, so asking is cheap,
    # and the window to check it against is the one just found wrong.
    # @return [Boolean] whether something was applied or cut, so asking again may help
    def after_overflow(error, iteration:)
      return false unless error.context_overflow?

      @overflow.note!(error)
      applied = @apply.call(@conversation, context: @context, emit: @emit).applied?
      return false unless cut?(iteration, refused: true) || applied

      @emit.call({ type: :generation_retrying, iteration: iteration, restarted: true, reason: LLMContextOverflow::REASON,
                   status: error.status, error_class: error.class.name, error_message: error.message })
      true
    end

    private

    # Before a request: sizes it, and cuts when it is over the limit.
    def cut_before?(measured, window, iteration)
      return false unless @cut

      @size, @window = @context.prompt_size(measured.chars, window: window, image_tokens: measured.image_tokens)
      cut?(iteration)
    end

    def cut?(iteration, refused: false)
      return false unless @cut&.call(@conversation, size: @size, window: @window, refused: refused, iteration: iteration, emit: @emit)

      @context.edited!
      true
    end
  end
end
