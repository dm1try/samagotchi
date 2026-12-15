# frozen_string_literal: true

require_relative "llm_context_view"
require_relative "llm_context_edit"
require_relative "llm/utf8_scrub"

module Samagotchi
  class LLMContextView
    # The marks on a side copy (LLMContextView.side): +hidden+ on each copy
    # whose text is what the model reads, +left_out+ (LEFT_OUT) too on a
    # dropped step's copies. They live on the copies only, never in a
    # session (a fork takes them off: Plugin::Sessions#fork).
    HIDDEN = :hidden

    # What a side copy loses besides its text: what still holds the
    # original (images, saved API blocks, thinking, calls, display text) and
    # the view's own marks.
    SIDE_DROPPED = %i[images image_counts anthropic_content thinking tool_calls display display_refs
                      preserve_literals].freeze

    # The conversation as a side request may read it (messages-edit P2b,
    # design 13): what you or a plugin hid or masked (a drop or a replace
    # in force, the always-on kinds) stays out of every later request to a
    # model, the recap, /btw, a plugin's ctx.messages and the objectives
    # checks too. What the agent forgot to save space (a forget, chi's stale
    # stubs) is not applied here: it can still be read.
    #
    # The entries in their places, never fewer, so every count and position
    # (the recap's covered, block fix's anchor, ToolIds' derived ids) holds.
    # Each entry the view changes for an always-on edit is a copy whose
    # content is what the model reads, marked +hidden+, with the applied
    # always-on edits taken off and nothing else of the original left on it
    # (SIDE_DROPPED). A dropped step's copies (its model entry too: no call,
    # no arguments) are empty and also marked +left_out+: text readers skip
    # them. A step the view sends in its safe form (one part of it holds no
    # sent edit) keeps its call, as the request does. Every other entry is
    # the stored one; with no always-on edit, the same Array.
    #
    # Call it on the whole conversation before any slice (refs count by
    # position) and before any JSON copy. The readers: docs/internals/llm-context-forget.md
    # ("Hidden or masked text and the side requests").
    # @param conversation [Array<Hash>] symbol-keyed entries
    # @return [Array<Hash>]
    def self.side(conversation)
      conversation = Array(conversation)
      return conversation if conversation.none? { |entry| entry.is_a?(Hash) && LLMContextEdit.drop_on?(entry) }

      view = Side.new
      scrubbed = LLM::Utf8Scrub.messages(conversation)
      sent = view.messages(scrubbed)
      conversation.each_with_index.map do |entry, index|
        copy = sent[index]
        if left_out?(copy)
          entry.except(*SIDE_DROPPED, :edits).merge(content: "", LEFT_OUT => true, HIDDEN => true)
        elsif copy.equal?(scrubbed[index])
          entry
        else
          side_copy(entry, copy, view)
        end
      end
    end

    # Whether +entry+ is a side copy of a hidden or masked entry.
    def self.hidden?(entry) = entry.is_a?(Hash) && entry[HIDDEN] == true

    # +conversation+ for a text reader: side's copies, a dropped step's
    # left out.
    def self.side_text(conversation) = side(conversation).reject { |entry| left_out?(entry) }

    def self.side_copy(entry, copy, view)
      kept = LLMContextEdit.on(entry).reject { |_id, edit| view.sends?(edit) }.keys
      saved = entry[:edits].is_a?(Hash) ? entry[:edits].select { |id, _| kept.include?(id.to_s) } : {}
      side = entry.except(*SIDE_DROPPED, :edits).merge(content: copy[:content], HIDDEN => true)
      saved.empty? ? side : side.merge(edits: saved)
    end
    private_class_method :side_copy

    # The view side reads through: under none (the always-on kinds only),
    # its left-out steps marked, no note line added to a sent result (that
    # result is not hidden; it goes out as stored).
    class Side < LLMContextView
      private

      def leave_out(_conversation, sent, steps, _group)
        steps.each { |step| step.indexes.each { |at| sent[at] = sent[at].merge(LEFT_OUT => true) } }
        sent
      end
    end
    private_constant :Side
  end
end
