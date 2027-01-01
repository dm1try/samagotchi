# frozen_string_literal: true

require_relative "model_profile"
require_relative "model_markup"
require_relative "thinking_tails"

module Samagotchi
  # The one-line system note a turn leaves in the conversation when it ends
  # without an answer: failed before the model replied, cancelled, or over
  # with nothing visible. The UIs show these ends live (`turn failed …`, a
  # cancel line, `no answer: …`), but the model saw
  # none of that on its next turn: the session held an unanswered user
  # message and no reason. A tail system message, like a reminder or a
  # context note, keeps the prompt cache and is hidden by the UIs (they
  # show system messages only when `kind: note`).
  module TurnNote
    KIND = "turn_note"
    OPEN = "[SYSTEM: "
    CLOSE = "]"
    FAILED = "the previous turn failed before any answer: "
    # A failed turn whose work stayed (#failed_after): "failed after N tool
    # steps: <why>. Its work so far … stays; …".
    FAILED_AFTER = "the previous turn failed after "
    KEPT_WORK = ". Its work so far (tool calls, file changes) stays; "
    RESTORED = "The message went back to the user, who may send it again."
    ROLLED_BACK_WORK = "Those steps were taken out of the conversation, but what they did stays."
    EARLIER_LOST = "An earlier failed turn was taken out of the conversation too, but what it did stays."
    SHELL_CHANGES = "Shell commands may have changed more: check the files before you do the work again."
    FILE_PATHS_LISTED = 20
    FILE_PATHS_STORED = 200
    TASKS_LISTED = 5
    TASK_COMMAND_CHARS = 60
    RETRY_NUDGE = :retry_nudge
    EMPTY_ANSWER = :empty_answer
    # A failed-turn note's marker keys (#failed, #failed_after): +failed+ its
    # failure summary, +kept+ the tool steps its work kept (failed_after
    # only), +restored+ whether its prompt went back to the user, and +lost+
    # the steps, files and task ids of a rolled-back turn. Readers
    # (#failure, #failure_summary, #restored_failure, Bridge::TurnRanges)
    # use them, falling back to words for an older chi's note. Display only,
    # never sent (AnswerDisplay::DISPLAY_ONLY; payload builders send a system
    # message's content): the model's text is unchanged.
    FAILED_KEY = :failed
    KEPT_KEY = :kept
    RESTORED_KEY = :restored
    LOST_KEY = :lost
    MARKER_KEYS = [FAILED_KEY, KEPT_KEY, RESTORED_KEY, LOST_KEY].freeze
    # An empty step's thinking kept on the marker: its tail, so a model
    # that thought for minutes doesn't put megabytes in the session file.
    # The same cap as ThinkingTails' saved tails.
    STEP_CHARS = ThinkingTails::TAIL_CHARS
    # A step's native thinking starts with one of these; the cut keeps it,
    # so the UIs still find the thinking (MessageParts).
    THINK_OPENS = [ModelMarkup::THINK_OPEN, ModelProfile::GEMMA_THOUGHT_CHANNEL_OPEN].freeze

    module_function

    # @param summary [String] the error's one-line summary
    # @param restored [Boolean] the prompt went back to its sender (the
    #   failed user message is not in the conversation any more)
    # @param continued [Boolean] it was a continue turn (no user message)
    # @param wake [String, nil] what woke it, when chi started the turn and
    #   not the user ("the change in attached context pr-7"): the user
    #   wrote nothing, and wakes pause until they do
    # @param kept [String, nil] what becomes of the wake's news, after
    #   that (a delegate report's rings stay for the user's next turn)
    # @param steps [Integer, nil] the turn's tool results it got to
    #   (LLM::FailedTurn.progress). With +restored+ or +rolled_back+, the
    #   conversation took them out; otherwise its work stays.
    # @param files [Array<String>, nil] paths of successful write/edit calls,
    #   newest first (a rolled-back turn's note only)
    # @param tasks [Array<String|Hash>, nil] ids of all tasks the turn created;
    #   hashes are also accepted for callers that only have running tasks
    # @param running_tasks [Array<Hash>, nil] tasks of this turn still running
    # @param rolled_back [Boolean] the turn was rolled back without its prompt
    #   going back to a user (a wake turn)
    def failed(summary, restored: false, continued: false, wake: nil, kept: nil, steps: nil, files: nil, tasks: nil,
               running_tasks: nil, rolled_back: false)
      if steps && (restored || rolled_back)
        return rolled_back_failed(summary, steps, files: files, tasks: tasks, running_tasks: running_tasks,
                                  restored: restored, continued: continued, wake: wake, kept: kept)
      end
      return failed_after(summary, steps, continued: continued, wake: wake) if steps && !restored

      tail = if restored then RESTORED
             elsif wake
               "The wake turn for #{one_line(wake)} was not answered; chi starts no other wake turn until the user writes." +
                 (kept ? " #{one_line(kept)}" : "")
             elsif continued then "The continued turn stopped there."
             else "The user's last message was not answered."
             end
      marker = { FAILED_KEY => one_line(summary) }
      marker[RESTORED_KEY] = true if restored
      message("#{FAILED}#{one_line(summary)}. #{tail}").merge(marker)
    end

    # A rolled-back turn's tool calls ran even though their conversation
    # entries did not stay. Keep the facts in the note, but do not mark the
    # steps as kept: the UIs read +kept+ as work still in the conversation.
    def rolled_back_failed(summary, steps, files:, tasks:, running_tasks:, restored:, continued:, wake:, kept:)
      count = "#{steps} tool step#{"s" if steps != 1}"
      tail = if restored then RESTORED
             elsif wake
               "The wake turn for #{one_line(wake)} was not answered; chi starts no other wake turn until the user writes." +
                 (kept ? " #{one_line(kept)}" : "")
             elsif continued then "The continued turn stopped there."
             else "The user's last message was not answered."
             end
      running = running_tasks.nil? ? Array(tasks).select { |task| task.is_a?(Hash) } : Array(running_tasks)
      task_ids = (Array(tasks) + running).map { |task| task.is_a?(Hash) ? task[:id] : task }
                                      .compact.map(&:to_s).uniq
      text = "#{FAILED_AFTER}#{count}: #{one_line(summary)}. #{ROLLED_BACK_WORK}"
      paths = file_list(files)
      text << " Files written or edited: #{paths}." unless paths.empty?
      text << still_running(running)
      text << " #{SHELL_CHANGES} #{tail}"
      marker = { FAILED_KEY => one_line(summary),
                 LOST_KEY => { steps: steps, files: file_paths(files).first(FILE_PATHS_STORED), tasks: task_ids } }
      marker[RESTORED_KEY] = true if restored
      message(text).merge(marker)
    end

    def file_paths(files)
      Array(files).map { |path| one_line(path) }.reject(&:empty?).uniq
    end

    # At most twenty paths, each once, in the order supplied (newest first).
    def file_list(files)
      paths = file_paths(files)
      listed = paths.first(FILE_PATHS_LISTED)
      more = paths.size - listed.size
      "#{listed.join(", ")}#{" and #{more} more" if more.positive?}"
    end

    # A turn that failed partway, its work kept: "the previous turn failed
    # after 3 tool steps: <why>. Its work so far (tool calls, file changes)
    # stays; …".
    def failed_after(summary, steps, continued: false, wake: nil)
      count = "#{steps} tool step#{"s" if steps != 1}"
      tail = if wake
               "the wake turn for #{one_line(wake)} stopped there; chi starts no other wake turn until the user writes."
             elsif continued then "the continued turn stopped there."
             else
               "the user's last message is not answered yet."
             end
      message("#{FAILED_AFTER}#{count}: #{one_line(summary)}#{KEPT_WORK}#{tail}")
        .merge(FAILED_KEY => one_line(summary), KEPT_KEY => steps)
    end

    # A failed-turn note's marker (#failed, #failed_after)
    # as {summary:, kept:} (kept: the steps its work kept, nil for one that
    # kept nothing), or nil: not a note, or one an older chi wrote without
    # the marker (its words are the fallback, #failure_summary).
    # @return [Hash, nil]
    def failure(entry)
      return nil unless note?(entry)

      summary = entry[FAILED_KEY]
      return nil unless summary.is_a?(String)

      kept = entry[KEPT_KEY]
      { summary: summary, kept: kept.is_a?(Integer) ? kept : nil }
    end

    # The failure summary of the failed-turn note at the tail of +messages+
    # (behind context notes at most), either kind (rolled back, or its work
    # kept), or nil without one: its marker (#failure), the words for an
    # older chi's note.
    def failure_summary(messages)
      list = Array(messages)
      index = trailing_index(list)
      return nil unless index

      marked = failure(list[index])
      return marked[:summary] if marked

      text = list[index][:content].to_s
      if text.start_with?("#{OPEN}#{FAILED}")
        text["#{OPEN}#{FAILED}".length..].sub(/\. [^.]*\.\]\z/, "")
      elsif text.start_with?("#{OPEN}#{FAILED_AFTER}") && text.include?(KEPT_WORK)
        text[0...text.rindex(KEPT_WORK)].sub(/\A#{Regexp.escape(OPEN + FAILED_AFTER)}\d+ tool steps?: /, "")
      end
    end

    # @param reason [Symbol, String, nil] the cancel reason (:ctrl_c, :user…)
    # @param seconds [Numeric, nil] how long the turn had run
    # @param shown [Boolean] visible text had streamed (an `[interrupted]`
    #   model message precedes this note): an answer, or only narration
    #   before a tool call, so the note says "reply"
    # @param running_tasks [Array<Hash>] {id:, command:} of this session's
    #   background tasks still running: a Stop doesn't end them
    # @param stopped_by [Cut, nil] the Cut of a hook that stopped it
    #   (stop_turn, or a cut with no retry left)
    def cancelled(reason, seconds: nil, shown: false, running_tasks: [], stopped_by: nil)
      why = reason.to_s.empty? ? "" : " (#{reason.to_s.tr("_", "-")}#{stopper(stopped_by)})"
      after = seconds ? " after #{seconds.round}s" : ""
      what = shown ? "the reply above ends where it was cut off." : "no answer had been shown."
      message("the previous turn was cancelled#{why}#{after}; #{what}#{still_running(running_tasks)}")
    end

    # " <by>: <reason>" of the hook whose Cut stopped the turn, as far as known.
    def stopper(stopped_by)
      return "" if stopped_by.nil?

      by = one_line(stopped_by.by)
      reason = one_line(stopped_by.reason)
      [by.empty? ? nil : " #{by}", reason.empty? ? nil : ": #{reason}"].compact.join
    end

    def still_running(tasks)
      return "" if tasks.empty?

      listed = tasks.first(TASKS_LISTED).map do |task|
        command = one_line(task[:command])
        command = "#{command[0, TASK_COMMAND_CHARS - 1]}…" if command.length > TASK_COMMAND_CHARS
        "task #{task[:id]} (#{command})"
      end
      listed << "#{tasks.size - TASKS_LISTED} more (task_list)" if tasks.size > TASKS_LISTED
      " Still running: #{listed.join(", ")}. Continue with task_wait <id> or stop with task_stop <id>."
    end

    # The model reads the text only. The marker (EMPTY_ANSWER) is for the
    # UIs, which draw the turn's notice and steps from it after a reload:
    # +retries+ the empty-answer retries spent, +steps+ the empty
    # generations as model messages (their thinking; the loops keep them out
    # of the conversation, where they'd be empty assistant turns), each
    # text cut to its last STEP_CHARS. Never
    # sent: the payload builders send a system message's content, and the
    # copies for hooks, plugins and the recap drop it (AnswerDisplay.strip).
    # +refusal+: the provider refused the answer (ModelResult#refusal:
    # {category:} or {}), kept on the marker and said in the note.
    def empty(retries: 0, steps: [], refusal: nil)
      marker = { retries: retries.to_i }
      marker[:steps] = steps.map { |step| capped_step(step) } unless steps.empty?
      marker[:refusal] = refusal if refusal
      what = if refusal
               "the previous turn's answer was refused by the provider#{refusal_category(refusal)}"
             else
               "the previous turn ended with no visible answer (thinking only, or nothing)"
             end
      message("#{what}. The user's last message is still unanswered.")
        .merge(EMPTY_ANSWER => marker)
    end

    # " (cyber)" for a refusal that names its category, else "".
    def refusal_category(refusal)
      category = (refusal[:category] if refusal.is_a?(Hash)).to_s.strip
      category.empty? ? "" : " (#{one_line(category)})"
    end

    def capped_step(step)
      step.slice(:role, :content, :thinking).to_h do |key, value|
        [key, key == :role || !value.is_a?(String) ? value : tail_of(value)]
      end
    end

    # The last STEP_CHARS of +text+ after a line saying how much was cut
    # (and the thinking's opening tag when it had one); short text as is.
    def tail_of(text)
      return text if text.length <= STEP_CHARS

      open = THINK_OPENS.find { |tag| text.start_with?(tag) }
      "#{open}[… #{text.length - STEP_CHARS} earlier characters cut]\n#{text[-STEP_CHARS..]}"
    end

    # The empty-answer marker of +entry+, or nil.
    def empty_answer(entry)
      return nil unless note?(entry)

      marker = entry[EMPTY_ANSWER]
      marker.is_a?(Hash) ? marker : nil
    end

    # The notice every UI shows for a turn that ended with no answer:
    # "no answer: the model returned nothing (after 1 retry)", or for a
    # +refusal+ (the marker's) "no answer: refused by the provider (cyber)"
    # (turn_events.js emptyAnswerLine words it the same).
    def empty_answer_line(retries, refusal: nil)
      return "no answer: refused by the provider#{refusal_category(refusal)}" if refusal

      count = retries.to_i
      after = if count.positive?
                " (after #{count} #{count == 1 ? "retry" : "retries"})"
              else
                ""
              end
      "no answer: the model returned nothing#{after}"
    end

    # The hidden nudge before a retry of an empty answer (EmptyAnswerRetry):
    # the model never sees its empty generation, so it is told what happened.
    # It asks to go on with the task, like cut_retry: "answer now" made a
    # mid-task model stop and report before its last steps.
    def empty_retry
      retry_nudge(message("your last reply had no visible answer. Continue the task with your next tool call, " \
                          "or answer if it is done."))
    end

    # The hidden nudge before a retry of a reply that came back as a tool call
    # written as text, which the host could not read (ChatLoop's
    # LLM::StrayToolCall): nothing ran, and the text is not in the history, so
    # the model is told what it is being asked for again.
    def malformed_retry
      retry_nudge(message("your last reply was a tool call written as plain text, and the host could not read it, " \
                          "so nothing ran. Call the tool again as a real tool call, or answer in plain text."))
    end

    # The hidden nudge before a retry of a generation a plugin cut
    # (stop_generation): +by+ is the bundle, +reason+ what it said.
    def cut_retry(by, reason)
      why = reason.to_s.strip.empty? ? "" : ": #{one_line(reason)}"
      retry_nudge(message("your last reply was cut off by #{by || "a plugin"}#{why}. Don't start the same reasoning " \
                          "again; continue the task with your next tool call, or answer if it is done."))
    end

    # A retry nudge is marked, so the spent one is found by the mark
    # whatever its words (KernelLoop drops it when the retry fails too).
    def retry_nudge(note)
      note.merge(RETRY_NUDGE => true)
    end

    def retry_nudge?(entry)
      entry.respond_to?(:[]) && entry[RETRY_NUDGE] == true
    end

    def note?(entry)
      return false unless entry.respond_to?(:[])

      entry[:kind].to_s == KIND
    end

    # The step-limit offer answered Stop (no reason): the partial turn
    # stays, and the model reads that it wasn't continued.
    def not_continued
      message("the previous turn ran out of steps before it answered, and the user chose not to continue it. " \
              "Its work so far (tool calls, file changes) stays; wait for the user's next message.")
    end

    def message(text)
      { role: "system", content: "#{OPEN}#{text}#{CLOSE}", kind: KIND }
    end

    # +messages+ plus +note+, in place of a note already at the tail (behind
    # context notes at most): failed retries leave one note, not a pile. A
    # replaced rolled-back note's lost facts stay with the new failure.
    def replace_trailing(messages, note)
      list = Array(messages).dup
      index = trailing_index(list)
      note = carry_lost(list[index], note) if index && failure(list[index]) && failure(note)
      list.delete_at(index) if index
      list << note
    end

    # Keep facts from a replaced lost note without changing the new failure's
    # own text. Only marker data is read; the new sentence names facts from the
    # old marker that the new turn's own marker does not already have.
    def carry_lost(previous, note)
      old = lost_of(previous)
      return note unless old

      current = lost_of(note) || {}
      old_files = file_paths(lost_value(old, :files))
      current_files = file_paths(lost_value(current, :files))
      old_tasks = marker_tasks(old)
      current_tasks = marker_tasks(current)
      files = (current_files + old_files).uniq.first(FILE_PATHS_STORED)
      tasks = (current_tasks + old_tasks).map(&:to_s).uniq
      sentence = earlier_lost_sentence(old_files - current_files, old_tasks - current_tasks)
      content = note[:content].to_s
      content = "#{content.delete_suffix(CLOSE)}#{sentence}#{CLOSE}" unless sentence.empty?
      marker = note.reject { |key, _| key.to_s == LOST_KEY.to_s }
      marker[LOST_KEY] = { steps: lost_value(current, :steps) || lost_value(old, :steps),
                           files: files, tasks: tasks }
      marker.merge(content: content)
    end

    def earlier_lost_sentence(files, tasks)
      parts = []
      parts << "Files written or edited: #{file_list(files)}." unless files.empty?
      unless tasks.empty?
        listed = tasks.first(TASKS_LISTED)
        more = tasks.size - listed.size
        text = listed.join(", ")
        text << " and #{more} more" if more.positive?
        parts << "Tasks it started: #{text} (see task_list)."
      end
      return "" if parts.empty?

      " #{EARLIER_LOST} #{parts.join(" ")}"
    end

    def marker_tasks(lost)
      Array(lost_value(lost, :tasks)).map(&:to_s)
    end

    def lost_of(entry)
      return nil unless entry.is_a?(Hash)

      lost = entry.key?(LOST_KEY) ? entry[LOST_KEY] : entry[LOST_KEY.to_s]
      lost.is_a?(Hash) ? lost : nil
    end

    def lost_value(lost, key)
      lost.key?(key) ? lost[key] : lost[key.to_s]
    end

    # A copy of +messages+ without the note at its tail (behind context
    # notes at most).
    def without_trailing(messages)
      list = Array(messages).dup
      index = trailing_index(list)
      list.delete_at(index) if index
      list
    end

    # A copy of +messages+ without the note at its tail when that note is a
    # retry nudge (anything else stays: an earlier turn's note is what says
    # why that turn ended).
    def without_trailing_nudge(messages)
      list = Array(messages).dup
      index = trailing_index(list)
      list.delete_at(index) if index && retry_nudge?(list[index])
      list
    end

    # The index of the note at the tail of +list+ (behind context notes at
    # most), or nil.
    def trailing_index(list)
      index = list.length - 1
      index -= 1 while index >= 0 && list[index][:role].to_s == "system" && !note?(list[index])
      index >= 0 && note?(list[index]) ? index : nil
    end

    # The failure summary of the note at the tail of +messages+ (behind
    # context notes at most) when it says a failed turn's prompt went back
    # to the user, else nil: the prompt is not in the conversation any more
    # (the session's last_prompt holds it), so a UI shows it from here.
    def restored_failure(messages)
      list = Array(messages)
      index = trailing_index(list)
      return nil unless index

      entry = list[index]
      if entry.key?(RESTORED_KEY) || entry.key?(RESTORED_KEY.to_s)
        restored = entry.key?(RESTORED_KEY) ? entry[RESTORED_KEY] : entry[RESTORED_KEY.to_s]
        marked = failure(entry)
        return marked[:summary] if restored == true && marked

        return nil
      end

      text = entry[:content].to_s
      prefix = "#{OPEN}#{FAILED}"
      suffix = ". #{RESTORED}#{CLOSE}"
      return nil unless text.start_with?(prefix) && text.end_with?(suffix)

      text[prefix.length...-suffix.length]
    end

    # The last message is a reply cut short (`[interrupted]`).
    def interrupted_tail?(messages)
      last = Array(messages).last
      !!(last && last[:interrupted])
    end

    def one_line(text)
      text.to_s.gsub(/\s+/, " ").strip
    end
  end
end
