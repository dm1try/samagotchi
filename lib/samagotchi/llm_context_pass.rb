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
    def initialize(conversation, context, overflow:, emit:, apply:)
      @conversation = conversation
      @context = context
      @overflow = overflow
      @emit = emit
      @apply = apply
    end

    # Before a request. The size is taken before the apply, so hard_edge
    # estimates the prompt about to be sent; the status counts what the
    # view sends after it. A rise that asks the model for a change puts its
    # line on the tail (the prompt cache keeps its prefix). A +window+ that
    # isn't known (nil) leaves out the status and the line.
    # @yieldreturn [Measure] the request as the conversation is now
    # @return [Measure] the request to send
    def prepare(iteration:, window:)
      measured = yield
      outcome = @apply.call(@conversation, context: @context, emit: @emit, prompt_chars: measured.chars, window: window,
                                           image_tokens: measured.image_tokens)
      measured = yield if outcome.applied?
      return measured unless window

      event = @context.observe(measured.chars, iteration_index: iteration - 1, window: window, image_tokens: measured.image_tokens)
      @emit.call({ type: :context_status, iteration: iteration, **event }) if event
      guidance = @context.take_guidance
      return measured unless guidance

      @conversation << guidance
      yield
    end
  end
end
