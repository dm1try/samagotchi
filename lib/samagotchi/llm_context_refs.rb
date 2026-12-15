# frozen_string_literal: true

require "digest"
require_relative "answer_tail"
require_relative "context_note"
require_relative "degrade"
require_relative "speaker"
require_relative "tool_ids"
require_relative "llm_context_edit"
require_relative "llm_context_view"
require_relative "model_profile"
require_relative "tool_call_parser"

module Samagotchi
  # How a caller names an entry of a conversation for an edit
  # (LLMContextBatch), and the check that the name still fits:
  # - a tool result: its ToolIds id, "t41";
  # - a step (the model's entry that calls tools and the results of those
  #   calls): "step:" and the id of one of its results, "step:t41";
  # - any other entry: "#57:3fa2", its position (counted as ToolIds.refs_at
  #   counts: as if the conversation had its system head) and 4 hex of a
  #   check value of its role and text (#check).
  # A restore may also name a whole batch by its id ("b7k2").
  #
  # A ref is made and checked on the conversation the edit lands on (the
  # turn's own copy during a turn, the stored one between turns). The check
  # value is the same for an entry in the stored session and in a turn's
  # copy: the native loop strips the thought blocks of older model replies
  # in its copy (KernelLoop#sanitize_history), so the check reads a model
  # entry's text without them, and never its edits, times or thinking. A
  # ref that no longer fits is refused (:changed). Nothing new is stored.
  module LLMContextRefs
    STEP_PREFIX = "step:"
    ENTRY = /\A#(\d+):([0-9a-f]{4})\z/
    BATCH = /\Ab[0-9a-f]{4}\z/

    # A tool result: the tool_response entry's index and the run's id.
    Output = Data.define(:ref, :index, :id)
    # A step: its model entry's index and its results, [[index, id], …].
    Step = Data.define(:ref, :model, :results) do
      def indexes = [model, *results.map(&:first)].uniq
    end
    # Any other entry, by its index.
    Entry = Data.define(:ref, :index)
    # A whole batch (a restore only).
    Batch = Data.define(:ref)
    # A ref that names nothing it may: +reason+ is a key of WORDS.
    Refusal = Data.define(:ref, :reason) do
      def why = WORDS.fetch(reason)
    end

    # The words of a refusal (copied, never retyped: +no_output+ is
    # LLMContextForget's, +derived+ WorkingSetSteer::Refused's :derived
    # without its "nothing to drop: ").
    WORDS = {
      changed: "the conversation changed: list again",
      no_output: "no output with that id in context",
      derived: "an older session's output that chi can't name",
      system_prompt: "the system prompt: edit the memories or AGENTS.md instead",
      whole_step: "the whole step or nothing",
      tool_result: "a tool result: name it by its id (ids look like t42)"
    }.freeze

    module_function

    # What +ref+ names on +conversation+, or a Refusal.
    # @return [Output, Step, Entry, Batch, Refusal]
    def resolve(conversation, ref)
      ref = ref.to_s
      return Batch.new(ref: ref) if ref.match?(BATCH)
      return step(conversation, ref) if ref.start_with?(STEP_PREFIX)
      return entry(conversation, ref) if ref.start_with?("#")

      index = output_index(conversation, ref)
      index ? Output.new(ref: ref, index: index, id: ref) : Refusal.new(ref: ref, reason: :no_output)
    end

    # The ref of +conversation+[+index+] as a whole entry: "#57:3fa2".
    def entry_ref(conversation, index)
      "##{position(conversation, index)}:#{check(conversation[index])}"
    end

    # The ref of the step whose model entry is at +model+: "step:t41" (its
    # first result's id), nil when it has no named result.
    def step_ref(conversation, model)
      first = LLMContextView.step_results(conversation, model).first
      ref = first && ToolIds.refs_at(conversation, first).first
      ref && !ref.derived? ? "#{STEP_PREFIX}#{ref.id}" : nil
    end

    # The refs of a turn's opening and of its answer (AnswerTail's: the one
    # a UI shows), as {opening:, answer:}, each nil when it has none: what
    # the page stamps on a turn's live bubbles (Bridge#tail_frame, chi web's
    # tail read). +turn_id+: that turn's, else the newest answer's turn.
    # The callers ask only in a conversation that holds an edit
    # (LLMContextEdit.saved_in?): without one their answers stay as they were.
    def turn_refs(conversation, turn_id: nil)
      answer = AnswerTail.find(conversation, turn_id: turn_id)
      at = answer && conversation.rindex { |entry| entry.equal?(answer) }
      opening = if turn_id.to_s.empty?
                  at && (0..at).reverse_each.find { |index| Speaker.turn_prompt?(conversation[index]) }
                else
                  conversation.rindex { |entry| Speaker.turn_prompt?(entry) && entry[:turn_id].to_s == turn_id.to_s }
                end
      { opening: opening && entry_ref(conversation, opening), answer: at && !LLMContextView.step?(answer) ? entry_ref(conversation, at) : nil }
    end

    # Bridge#tail_frame's part: {refs: #turn_refs} in a conversation that
    # holds an edit (LLMContextEdit.saved_in?), {} otherwise or on a failure
    # (logged once: the page then stamps nothing).
    def tail_refs(conversation, turn_id)
      Degrade.call(:bridge, "tail_refs_failed", fallback: {}) do
        LLMContextEdit.saved_in?(conversation) ? { refs: turn_refs(conversation, turn_id: turn_id) } : {}
      end
    end

    # +index+ counted as ToolIds.refs_at counts it.
    def position(conversation, index)
      ContextNote.system_head?(conversation.first) ? index : index + 1
    end

    # 4 hex of the entry's role and text (a model entry's without its
    # thought blocks; a parts list's text parts; #text, public: the
    # listing and the Guard tell an answer by it).
    def check(entry)
      Digest::SHA256.hexdigest("#{entry[:role]}\n#{text(entry)}")[0, 4]
    end

    def text(entry)
      content = entry[:content]
      text = if content.is_a?(Array)
               content.filter_map { |part| part.is_a?(Hash) ? (part[:text] || part["text"]) : nil }.join("\n")
             else
               content.to_s
             end
      entry[:role].to_s == "model" ? without_thought(text) : text
    end

    # Both native profiles' thought blocks out (a session may have
    # switched models); a chat model entry has none in its content.
    def without_thought(text)
      @gemma ||= ToolCallParser::Gemma.new(ModelProfile.gemma4)
      @qwen ||= ToolCallParser::Qwen.new(ModelProfile.qwen36)
      @qwen.strip_thought(@gemma.strip_thought(text))
    end

    def step(conversation, ref)
      id = ref.delete_prefix(STEP_PREFIX)
      index = output_index(conversation, id)
      return Refusal.new(ref: ref, reason: :no_output) unless index

      model = index - 1
      model -= 1 while model.positive? && conversation[model][:role].to_s == "tool_response"
      unless model >= 0 && LLMContextView.step?(conversation[model])
        return Refusal.new(ref: ref, reason: :no_output)
      end

      results = LLMContextView.step_results(conversation, model).flat_map do |at|
        ToolIds.refs_at(conversation, at).map { |run| [at, run] }
      end
      return Refusal.new(ref: ref, reason: :derived) if results.empty? || results.any? { |_, run| run.derived? }

      Step.new(ref: ref, model: model, results: results.map { |at, run| [at, run.id] })
    end

    def entry(conversation, ref)
      match = ENTRY.match(ref)
      return Refusal.new(ref: ref, reason: :changed) unless match

      head = ContextNote.system_head?(conversation.first)
      index = head ? match[1].to_i : match[1].to_i - 1
      found = index >= 0 ? conversation[index] : nil
      return Refusal.new(ref: ref, reason: :changed) unless found.is_a?(Hash) && check(found) == match[2]
      return Refusal.new(ref: ref, reason: :system_prompt) if head && index.zero?
      return Refusal.new(ref: ref, reason: :tool_result) if found[:role].to_s == "tool_response"
      return Refusal.new(ref: ref, reason: :whole_step) if LLMContextView.step?(found)

      Entry.new(ref: ref, index: index)
    end

    # The index of the tool_response entry holding the output +id+.
    def output_index(conversation, id)
      conversation.each_index.find do |index|
        entry = conversation[index]
        entry[:role].to_s == "tool_response" && Array(entry[:tool_ids]).include?(id)
      end
    end

    private_class_method :step, :entry, :without_thought
  end
end
