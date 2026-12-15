# frozen_string_literal: true

require "time"
require_relative "answer_tail"
require_relative "cache_confirm"
require_relative "llm_context_apply"
require_relative "llm_context_batch"
require_relative "llm_context_edit"
require_relative "llm_context_listing"
require_relative "llm_context_notice"
require_relative "llm_context_refs"
require_relative "llm_context_view"
require_relative "log"
require_relative "speaker"

module Samagotchi
  # After a Revise, the old answer is not sent (messages-edit P6, decided
  # 13): when a Revise turn completed and stamped the turn it revised
  # (TurnStages::VerifyAnchors#stamp_opening returned its ReviseAnchor),
  # chi drops that turn's final answer from what the model is sent, by
  # itself and without a question: one LLMContextBatch drop, `by: "chi"`,
  # note "revised in turn N" (N: the Revise turn's number, as the list of
  # edits counts turns). Only the answer: the revised turn's opening (the
  # user's message) and its steps stay sent, as the new answer builds on
  # that work. The one edit chi makes with the forget setting off (a drop
  # is always on).
  #
  # It runs in Engine#end_turn's event step on the messages the turn keeps,
  # so it lands where every staged edit is applied at the turn's end. No
  # card: the cost is on the turn's ✂ row (+emit+, moment :turn_end: what
  # it frees and what the next turn reads again) and in the log
  # (llm_context_edit, via "revise"). It is in the list of edits like any
  # edit, and Restore sends both versions again. A canceled or failed
  # Revise has no anchor: nothing to drop. A failure never breaks the
  # turn's end (logged).
  module ReviseDrop
    BY = "chi"
    NOTE = "revised in turn %<turn>s"

    module_function

    # Drops the old answer of +revises+'s turn on +kept+ (the turn's kept
    # messages, changed in place: the answer's entry is replaced by a copy
    # that holds the edit, so no other copy of the conversation, a
    # checkpoint, shares it). nil when there is nothing to drop (no anchor,
    # no answer, an answer already dropped).
    # @param kept [Array<Hash>, nil]
    # @param turn_id [String] the Revise turn's id
    # @param revises [ReviseAnchor, nil] what stamp_opening returned
    # @param strategy [Symbol, Array<Symbol>] the turn's LLM context
    #   strategy (the cost is weighed under it)
    # @param emit [#call, nil] the turn's stream (the ✂ row)
    # @param price [ModelPrice, nil] the model's, for the cost's bracket
    # @param model [String, nil] the model's name, for the log
    # @return [LLMContextBatch::Result, nil]
    def call(kept, turn_id:, revises:, strategy: LLMContextView::NONE, emit: nil, price: nil, model: nil)
      return unless revises && kept.is_a?(Array) && finished?(kept, turn_id)

      index = answer_index(kept, revises.turn_id.to_s)
      return unless index

      kept[index] = kept[index].dup
      note = format(NOTE, turn: turn_number(kept, turn_id))
      layers = LLMContextView.new(strategy: strategy).layers
      weigh = ->(pairs) { LLMContextApply.weigh(kept, layers: layers, edits: pairs) }
      request = LLMContextBatch::Request.new(
        ops: [LLMContextBatch::Op.new(kind: :drop, refs: [LLMContextRefs.entry_ref(kept, index)])], note: note
      )
      result = LLMContextBatch.call(kept, request, actor: BY, weigh: weigh)
      return unless result.stored?

      log(result, turn_id: turn_id, revised: revises.turn_id, model: model)
      emit&.call(event(kept, result, price: price))
      result
    rescue StandardError => e
      Log.warn(:turn, "revise_drop_failed", turn_id: turn_id, error: e.class.name, msg: e.message.to_s[0, 200])
      nil
    end

    # Whether the Revise turn +turn_id+ ends on a finished answer: its last
    # answer (AnswerTail) is no step (a turn stopped at its step limit can
    # end on a step with text; it has no new version yet).
    def finished?(kept, turn_id)
      answer = AnswerTail.turn_slice(kept, turn_id.to_s)&.reverse&.find { |message| AnswerTail.answer?(message) }
      !answer.nil? && !LLMContextView.step?(answer)
    end

    # The index in +kept+ of the final answer of the turn +turn_id+ (its
    # slice only: AnswerTail.find would fall back to the newest answer, the
    # new version), nil when it has none, it is a step, or it holds a drop
    # already (a second drop would hide the first in its was).
    def answer_index(kept, turn_id)
      slice = AnswerTail.turn_slice(kept, turn_id)
      answer = slice&.reverse&.find { |message| AnswerTail.answer?(message) }
      return if answer.nil? || LLMContextView.step?(answer)
      return if LLMContextEdit.on(answer)[LLMContextEdit::SELF]&.kind == LLMContextEdit::DROP

      kept.rindex { |entry| entry.equal?(answer) }
    end

    # The Revise turn's number, as the list of edits numbers turns
    # (LLMContextListing.turn_numbers at its opening; the newest turn when
    # no opening carries its id).
    def turn_number(kept, turn_id)
      numbers = LLMContextListing.turn_numbers(kept)
      at = kept.rindex { |entry| Speaker.turn_prompt?(entry) && entry[:turn_id].to_s == turn_id.to_s }
      at ? numbers[at] : numbers.last.to_i
    end

    # The ✂ row at the turn's end (LLMContextNotice), its line followed by
    # the cost words of an edit (LLMContextBatch::Guard.cost_sentence: what
    # the next turn reads again).
    def event(kept, result, price:)
      outcome = LLMContextApply::Outcome.new(applied: result.places.map(&:last), staged: 0,
                                             freed_chars: result.freed_chars, tail_chars: result.tail_chars,
                                             why: nil, places: result.places)
      event = LLMContextNotice.event(kept, outcome, moment: :turn_end)
      cost = LLMContextBatch::Guard.cost_sentence(nil, result.tail_chars, price: price, between_turns: true)
      event.merge(text: "#{event[:text]}. #{cost}")
    end

    def log(result, turn_id:, revised:, model:)
      Log.info(:model, "llm_context_edit", via: "revise", by: BY, batch: result.batch_id,
                                           refs: result.stored.join(","), what: "1 answer",
                                           freed_tokens: LLMContextBatch::List.tokens(result.freed_chars),
                                           tail_tokens: LLMContextBatch::List.tokens(result.tail_chars),
                                           sent: true, turn_id: turn_id, revised: revised, model: model)
    end

    private_class_method :finished?, :answer_index, :turn_number, :event, :log
  end
end
