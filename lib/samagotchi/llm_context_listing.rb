# frozen_string_literal: true

require_relative "cache_confirm"
require_relative "llm_context_edit"
require_relative "llm_context_refs"
require_relative "llm_context_stale"
require_relative "llm_context_view"
require_relative "token_usage"
require_relative "tool_ids"
require_relative "tools/ask_user_question"

module Samagotchi
  # What forget_outputs(list: …) answers (messages-edit P3): the agent's
  # own context as rows it can name, never their texts. One row per tool
  # output (its ToolIds id, "t41"), per step's call ("step:t41": the model
  # entry's own text and calls; its outputs have rows of their own, so no
  # size is counted twice) and per old answer ("#31:9c1e"), each with its
  # kind, its turn, its age in steps, its size, its tail (what the server
  # reads again when a change starts there) and its state (sent, or the
  # edit on it and that edit's batch). The biggest first, at most LIMIT a
  # call; a turn's number gives that turn's rows only.
  #
  # The refs are made on the conversation the call runs on (the turn's own
  # copy), as LLMContextRefs makes and checks them. The sizes are what the
  # view sends now (LLMContextView.chars, chars over
  # TokenUsage::CHARS_PER_TOKEN); a row's own size is what the entry holds,
  # so an edited row still says what its restore would send. The newest
  # answer is not listed: it stays. Nor is the user's answer to a question
  # (#user_answers), or the call of a step that holds one.
  module LLMContextListing
    LIMIT = 30
    # The turns named by size in the head line; the rest are summed up.
    TURNS_SHOWN = 3

    # One row: its ref, kind ("output", "step", "answer"), turn number,
    # age in steps, its own chars, the tail's chars and its state.
    Row = Data.define(:ref, :kind, :turn, :age, :chars, :tail, :state)

    module_function

    # @param conversation [Array<Hash>] the turn's conversation
    # @param layers [Array<Symbol>] the view's layers (the turn's)
    # @param turn [Integer, nil] one turn's rows only
    # @return [String] the tool's answer
    def call(conversation, layers:, turn: nil, limit: LIMIT)
      sent = LLMContextView.new(strategy: layers).messages(conversation)
      sizes = sent.map { |entry| LLMContextView.chars([entry]) }
      tails = suffix_sums(sizes)
      turns = turn_numbers(conversation)
      rows = rows(conversation, sizes: sizes, tails: tails, turns: turns)
      rows = rows.select { |row| row.turn == turn } if turn
      rows = rows.sort_by { |row| [-row.chars, row.tail] }
      shown = rows.first(limit)

      lines = [head(sizes, turns, conversation)]
      lines << turn_line(sizes, turns) unless turn
      lines << "turn #{turn}: nothing to list" if turn && rows.empty?
      lines.concat(shown.map { |row| line(row) })
      lines << more_line(rows.size - shown.size, rows, turn) if rows.size > shown.size
      lines.join("\n")
    end

    # "context: 113k tokens sent · 61 steps · 7 turns"
    def head(sizes, turns, conversation)
      count = turns.max || 0
      "context: #{tokens(sizes.sum)} tokens sent · #{LLMContextStale.step_count(conversation)} steps · " \
        "#{count} turn#{"s" unless count == 1}"
    end

    # "turn 4 · 38k    turn 7 · 31k    the others under 12k each": the
    # biggest turns by what they send, the rest under one bound.
    def turn_line(sizes, turns)
      totals = Hash.new(0)
      sizes.each_with_index { |size, index| totals[turns[index]] += size if turns[index].positive? }
      ranked = totals.sort_by { |number, chars| [-chars, number] }
      shown = ranked.first(TURNS_SHOWN).map { |number, chars| "turn #{number} · #{tokens(chars)}" }
      rest = ranked.drop(TURNS_SHOWN)
      unless rest.empty?
        under = ((rest.first.last / TokenUsage::CHARS_PER_TOKEN / 1000).floor + 1) * 1000
        shown << "the others under #{CacheConfirm.size_text(under)} each"
      end
      shown.join("    ")
    end

    # "t41 · output · turn 4 · 12 steps ago · 8.2k tokens · tail 70k · sent"
    def line(row)
      age = row.age.zero? ? "this step" : "#{row.age} step#{"s" unless row.age == 1} ago"
      "#{row.ref} · #{row.kind} · turn #{row.turn} · #{age} · #{tokens(row.chars)} tokens · tail #{tokens(row.tail)} · " \
        "#{row.state}"
    end

    def more_line(count, rows, turn)
      return "… #{count} more (the biggest are listed)" if turn

      biggest = rows.group_by(&:turn).max_by { |_, group| group.sum(&:chars) }&.first
      "… #{count} more: list: \"turn:#{biggest}\" shows one turn"
    end

    # Every row the agent may name, in the conversation's order.
    def rows(conversation, sizes:, tails:, turns:)
      steps = step_numbers(conversation)
      last = steps.last || 0
      newest_answer = conversation.rindex { |entry| answer?(entry) }
      user_answers = user_answers(conversation)
      row = lambda do |ref, kind, index, chars, edit|
        Row.new(ref: ref, kind: kind, turn: turns[index], age: last - steps[index], chars: chars, tail: tails[index],
                state: state(edit))
      end
      found = LLMContextStale.paired_runs(conversation).filter_map do |run|
        edit = LLMContextEdit.on(conversation[run.index])[run.ref.id]
        next if run.ref.derived? || (edit.nil? && user_answers.include?(run.ref.id))

        row.call(run.ref.id, "output", run.index, run.text.length, edit)
      end
      conversation.each_with_index do |entry, index|
        own = LLMContextEdit.on(entry)[LLMContextEdit::SELF]
        if LLMContextView.step?(entry)
          next if own.nil? && holds_answer?(conversation, index, user_answers)

          ref = LLMContextRefs.step_ref(conversation, index)
          found << row.call(ref, "step", index, LLMContextView.chars([entry.except(LLMContextView::LEFT_OUT)]), own) if ref
        elsif answer?(entry) && index != newest_answer
          found << row.call(LLMContextRefs.entry_ref(conversation, index), "answer", index, sizes_of(entry), own)
        end
      end
      found
    end

    # The ids of the outputs that hold the user's answer to a question of
    # the model's (ask_user_question, through call_tool too): the user's
    # words, which the agent may not forget (LLMContextForget). An entry
    # whose runs can't be paired with their calls for sure is taken for one
    # whole when it has such a result.
    # @return [Set<String>]
    def user_answers(conversation)
      lead = "[#{Tools::AskUserQuestion::NAME}]"
      # The texts first: most conversations hold no such result.
      held = conversation.each_index.select do |index|
        entry = conversation[index]
        entry[:role].to_s == "tool_response" && entry[:content].to_s.include?(lead) &&
          Tools::AskUserQuestion.answered?(entry[:content])
      end
      return Set.new if held.empty?

      paired = LLMContextStale.paired_runs(conversation).group_by(&:index)
      held.each_with_object(Set.new) do |index, ids|
        runs = paired[index]
        next ids.merge(ToolIds.refs_at(conversation, index).map(&:id)) unless runs

        runs.each do |run|
          ids << run.ref.id if run.call[:name].to_s == Tools::AskUserQuestion::NAME && Tools::AskUserQuestion.answered?(run.text)
        end
      end
    end

    # Whether a result of the step at +model+ is one of +user_answers+.
    def holds_answer?(conversation, model, user_answers)
      return false if user_answers.empty?

      LLMContextView.step_results(conversation, model).any? do |index|
        ToolIds.refs_at(conversation, index).any? { |ref| user_answers.include?(ref.id) }
      end
    end

    def sizes_of(entry) = LLMContextView.chars([entry])

    # A model entry without calls, with text: an answer.
    def answer?(entry)
      entry[:role].to_s == "model" && !LLMContextView.step?(entry) && !LLMContextRefs.text(entry).strip.empty?
    end

    # "sent", or the edit on the row and its batch (public: a plugin's rows
    # say it too, LLMContextPlugin): "forgotten (b7k2)",
    # "forgotten, staged (b7k2)", "dropped by the user (b3x9)", "edited by
    # redact (b1c2)", "shortened by chi (b2e0)" (its own cut), "stubbed by
    # chi" (an outdated output).
    def state(edit)
      return "sent" unless edit

      words = case edit.kind
              when :forget then edit.applied? ? "forgotten" : "forgotten, staged"
              when LLMContextEdit::DROP then "dropped by #{edit.who}"
              when LLMContextEdit::REPLACE then "edited by #{edit.who}"
              when LLMContextEdit::CUT then "shortened by chi"
              else "stubbed by chi"
              end
      edit.batch ? "#{words} (#{edit.batch})" : words
    end

    # Per entry, the chars sent from it to the end (public: LLMContextPlugin).
    def suffix_sums(sizes)
      total = 0
      sizes.reverse.map { |size| total += size }.reverse
    end

    # Per entry, its turn's number (0 before the first opener; public: the
    # card of a plugin's edit names the turns it reaches): a turn
    # opens at a user message with no kind or an entry that starts one
    # (as LLMContextView reads a turn's start).
    def turn_numbers(conversation)
      number = 0
      conversation.map do |entry|
        number += 1 if entry[:turn_start] == true || (entry[:role].to_s == "user" && entry[:kind].to_s.empty?)
        number
      end
    end

    # Per entry, the steps up to it (a step's own model entry counts).
    def step_numbers(conversation)
      count = 0
      conversation.map do |entry|
        count += 1 if entry[:role].to_s == "model" && !LLMContextStale.calls(entry).empty?
        count
      end
    end

    # "8.2k" from chars.
    def tokens(chars) = CacheConfirm.size_text((chars / TokenUsage::CHARS_PER_TOKEN).ceil)

    private_class_method :head, :turn_line, :line, :more_line, :rows, :holds_answer?, :sizes_of, :answer?, :step_numbers, :tokens
  end
end
