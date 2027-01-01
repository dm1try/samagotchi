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
    # original (images, saved API blocks, thinking, calls, display text, a
    # continue's note's data, a failed turn's facts) and
    # the view's own marks.
    SIDE_DROPPED = %i[images image_counts anthropic_content thinking tool_calls display display_refs
                      preserve_literals carried failed lost].freeze

    # The conversation as a side request may read it (messages-edit P2b,
    # design 13): what you or a plugin hid or masked (a drop or a replace
    # in force, the always-on kinds) stays out of every later request to a
    # model, the recap, /btw, a plugin's ctx.messages and the objectives
    # checks too. What only saves space (the agent's forget, chi's stale
    # stubs and its cut) is not applied here: it can still be read.
    #
    # The entries in their places, never fewer, so every count and position
    # (the recap's covered, block fix's anchor, ToolIds' derived ids) holds.
    # Each entry the view changes for an always-on edit is a copy whose
    # content is what the model reads, marked +hidden+, with the applied
    # always-on edits taken off and nothing else of the original left on it
    # (SIDE_DROPPED). A dropped step's copies (its model entry too: no call,
    # no arguments) are empty and also marked +left_out+: text readers skip
    # them. A step the view sends in its safe form (one part of it holds no
    # sent edit, or loaded tools) keeps its call, as the request does, with
    # the request's stub for its text. Every other entry is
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

    # The always-on edits in force on +conversation+ (what side swaps), as
    # [index, id, kind, batch, staged_at, note, text]: a new one between
    # two conversations is a drop or a replace that landed (Engine: the
    # recap that covers it is discarded).
    # @return [Set<Array>]
    def self.hidden_edits(conversation)
      view = Side.new
      Array(conversation).each_with_index.with_object(Set.new) do |(entry, index), found|
        next unless entry.is_a?(Hash) && LLMContextEdit.drop_on?(entry)

        LLMContextEdit.on(entry).each_value do |edit|
          found << [index, edit.id, edit.kind, edit.batch, edit.staged_at, edit.note, edit.text] if view.sends?(edit)
        end
      end
    end

    # +value+, a field copied from a user message (session.last_prompt, a
    # first_preview), for a side reader: as it is when nothing is hidden or
    # masked, or when it is the text (in +form+) of a user message that is
    # not; else the last (+from+ :first: the first) user text as the model
    # reads it, in +form+. A field that matches no message is never handed
    # out as it is once something is hidden.
    # @param messages [Array<Hash>] the stored conversation
    # @param sent [Array<Hash>] .side of it
    # @param form [#call] what the field makes of a message's text
    #   (Session.preview_of for a first_preview)
    def self.side_field(messages, sent, value, from: :last, form: ->(text) { text })
      return value if value.to_s.empty? || sent.equal?(messages)

      users = sent.each_index.select { |at| sent[at].is_a?(Hash) && sent[at][:role].to_s == "user" }
      return value if users.any? { |at| !hidden?(sent[at]) && form.call(user_text(messages[at])) == value }

      texts = users.map { |at| user_text(sent[at]) }.reject { |text| text.strip.empty? }
      form.call((from == :first ? texts.first : texts.last).to_s)
    end

    # A user message's text (a parts list's text parts, one per line).
    def self.user_text(message)
      content = message[:content]
      return content.to_s unless content.is_a?(Array)

      # both-keys: a content part, symbols when made and strings after a reload
      content.filter_map { |part| part.is_a?(Hash) ? part[:text] || part["text"] : nil }.join("\n")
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
      # A safe-form step's model entry: its text stubbed, its calls kept (as
      # the request has them).
      side[:tool_calls] = copy[:tool_calls] if step?(copy)
      saved.empty? ? side : side.merge(edits: saved)
    end
    private_class_method :side_copy

    # The view side reads through: under none (the always-on kinds only),
    # its left-out steps marked, no note line added to a sent result (that
    # result is not hidden; it goes out as stored).
    class Side < LLMContextView
      def sends?(edit) = edit.applied? && LLMContextEdit::ALWAYS_ON.include?(edit.kind)

      private

      def leave_out(_conversation, sent, steps, _group)
        steps.each { |step| step.indexes.each { |at| sent[at] = sent[at].merge(LEFT_OUT => true) } }
        sent
      end
    end
    private_constant :Side
  end
end
