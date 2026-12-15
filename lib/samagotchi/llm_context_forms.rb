# frozen_string_literal: true

require_relative "llm_context_batch"
require_relative "llm_context_edit"
require_relative "llm_context_refs"
require_relative "llm_context_view"
require_relative "tool_ids"
require_relative "tool_response"

module Samagotchi
  # What the page's Model's view draws in place of each edited part of a
  # conversation (messages-edit P4b, design 8): a pure read, as the list of
  # edits is (LLMContextBatch.list), so chi web builds it from a session
  # file or a worker's snapshot with no worker woken.
  #
  # - +entries+: a whole entry the view sends as a stub line (an answer, a
  #   message of yours, a note): by its index, the text the model reads and
  #   the edit's place in the list.
  # - +outputs+: a tool result's run, by its id: the text the model reads
  #   (+text+, a stub), or the line a dropped step's note adds after it
  #   (+added+, the view's note line on the nearest sent result before the
  #   step), or +left_out+ (a step the view leaves out whole).
  # - +list+: the list of edits under the same strategy (the chip's count,
  #   each edit's order number and who made it).
  #
  # Only what is sent now is here: an edit not in force (a forget waiting
  # for the turn's end, a forget with the forget setting off) changes
  # nothing the model reads, so the Model's view shows the entry as it is.
  # The texts come from LLMContextView#messages itself, never retyped.
  module LLMContextForms
    # A preview's length, as a row's output (MessageParts::OUTPUT_MAX): a
    # forget's kept lines can be long.
    TEXT_MAX = 4000

    # +entries+ {index => Hash}, +outputs+ {tool id => Hash}, +list+
    # (LLMContextBatch::List::Result), +edited+ (the conversation holds a
    # saved edit, in force or not: the page's items then carry their forms).
    Result = Data.define(:entries, :outputs, :list, :edited) do
      # Nothing the Model's view would draw otherwise, and no edit to list.
      def empty? = entries.empty? && outputs.empty? && list.empty?

      # The chip's numbers: edits in force, chi's stubs, waiting ones.
      def summary
        { count: list.count, stubs: list.stubs.number, waiting: list.waiting.size }
      end
    end

    module_function

    # Nothing to draw and nothing to list (a session without edits).
    def empty
      list = LLMContextBatch::List::Result.new(turns: [], waiting: [], stubs: LLMContextBatch::List::Stubs.new(number: 0, freed: 0),
                                               layers: [], sent: 0, whole: 0)
      Result.new(entries: {}, outputs: {}, list: list, edited: false)
    end

    # Whether +conversation+ holds a saved edit (LLMContextEdit.saved_in?).
    def edited?(conversation) = LLMContextEdit.saved_in?(conversation)

    # A conversation without one saved edit is #empty with no pass over it.
    # @param conversation [Array<Hash>] symbol keys at the top
    # @param strategy [Symbol, Array<Symbol>] the session's (the next turn's)
    # @return [Result]
    def build(conversation, strategy:, cwd: Dir.pwd)
      return empty unless edited?(conversation)

      list = LLMContextBatch.list(conversation, strategy: strategy, cwd: cwd)
      sent = LLMContextView.new(strategy: strategy).messages(conversation)
      edits = list.edits
      entries = {}
      outputs = {}
      conversation.each_with_index do |entry, index|
        now = sent[index]
        if entry[:role].to_s == "tool_response"
          next if now[:content] == entry[:content] && !LLMContextView.left_out?(now)

          output_forms(conversation, entry, now, index, edits, outputs)
        elsif now[LLMContextView::EDITED]
          edit = LLMContextEdit.on(entry)[LLMContextEdit::SELF]
          entries[index] = { text: preview(now[:content]) }.merge(place(edit, index, edits))
        end
      end
      added_places(conversation, sent, edits, outputs)
      Result.new(entries: entries, outputs: outputs, list: list, edited: true)
    end

    # Each run of the tool result at +index+ whose sent text differs from
    # its own: a stub, the line a dropped step's note added, or left out.
    def output_forms(conversation, entry, now, index, edits, outputs)
      refs = ToolIds.refs_at(conversation, index)
      saved = LLMContextEdit.on(entry)
      if LLMContextView.left_out?(now)
        refs.each { |ref| outputs[ref.id] = { left_out: true }.merge(place(saved[ref.id], index, edits)) }
        return
      end

      own = ToolResponse.runs(entry[:content], refs.size)
      sent = ToolResponse.runs(now[:content], refs.size)
      return unless own.size == refs.size && sent.size == refs.size

      refs.each_with_index do |ref, run|
        body = sent[run].body.to_s.sub(/\A\[##{Regexp.escape(ref.id)}\] /, "")
        mine = own[run].body.to_s
        next if body == mine

        form = if body.start_with?("#{mine}\n") && !saved.key?(ref.id)
                 { added: preview(body.delete_prefix("#{mine}\n")) }
               else
                 { text: preview(body) }.merge(place(saved[ref.id], index, edits))
               end
        outputs[ref.id] = form
      end
    end

    # The edits whose note an added line carries: each left-out step's own,
    # by the result the view put its line on (the nearest sent result
    # before the step in its turn, as LLMContextView#anchor finds it).
    def added_places(conversation, sent, edits, outputs)
      conversation.each_with_index do |entry, index|
        next unless entry[:role].to_s == "model" && LLMContextView.left_out?(sent[index])

        anchor = anchor(conversation, sent, index) or next
        id = ToolIds.refs_at(conversation, anchor).last&.id
        form = id && outputs[id]
        next unless form&.key?(:added)

        found = place(LLMContextEdit.on(entry)[LLMContextEdit::SELF], index, edits)
        form[:for] = ((form[:for] || []) + [found[:edit]]).uniq if found[:edit]
      end
    end

    def anchor(conversation, sent, index)
      (index - 1).downto(0) do |at|
        entry = conversation[at]
        return nil if entry[:turn_start] == true || (entry[:role].to_s == "user" && entry[:kind].to_s.empty?)
        return at if entry[:role].to_s == "tool_response" && !LLMContextView.left_out?(sent[at])
      end
      nil
    end

    # +edit+'s place in the list: its id there, its order number, who made
    # it and its kind ({} for an edit the list doesn't hold).
    def place(edit, index, edits)
      return {} unless edit

      found = edits.find do |made|
        made.indexes.include?(index) &&
          (edit.batch ? made.id == edit.batch : [made.kind, made.note, made.by, made.at] == [edit.kind.to_s, edit.note.to_s, edit.by.to_s, edit.staged_at])
      end
      return { kind: edit.kind.to_s, who: LLMContextBatch::List.who(edit.by) } unless found

      { edit: found.id, order: found.order, who: found.who, kind: found.kind }
    end

    def preview(text)
      text = text.to_s
      text.length > TEXT_MAX ? "#{text[0, TEXT_MAX]}…" : text
    end

    private_class_method :output_forms, :added_places, :anchor, :place, :preview
  end
end
