# frozen_string_literal: true

require_relative "tool_names"

module Samagotchi
  # Which background tasks a conversation started, read from its tool
  # results: a task_create's "task_id:" and an execute's hand-over at its
  # limit (or early, for a message); and from the SHELL_KEY field of the
  # user's own `!` line that became one. Messages only: no record is read and no
  # process looked at (Tools::TaskRuntime.running_created_in adds the
  # refresh). The worker's finish wake (TaskWatch, WorkerTaskWakes), the
  # Bridge's stop-task check, a turn's cancel note and SessionManager's
  # running-task check read it. web/public/task_stop.js has the JS twin of
  # handed_over_id (handedOverId).
  module TaskTranscript
    # A task_create result as the model gets it: its "[task_create]" lead,
    # after the one "ran as: …" line a gate-corrected call has.
    RAN_AS_LINE = "(?:ran as: [^\n]*\n)?"
    CREATED_BLOCK = /\A#{RAN_AS_LINE}\[task_create\]\ntask_id: (\S+)/
    CREATED_OUTPUT = /\A#{RAN_AS_LINE}(?:\[task_create\]\n)?task_id: (\S+)/

    # The field a `!` line's saved message names its task in (SessionCommands
    # #shell sets it; ChatLoop#plain keeps it, no request has it). A field,
    # never the message's text: anyone may type or print a hand-over's words.
    SHELL_KEY = :task_id

    # The first lines of a task tool's result, after a gate-corrected call's
    # "ran as: …" line: the tool and the task it looked at.
    LOOKED_BLOCK = /\A#{RAN_AS_LINE}\[(task_(?:wait|get|stop))\]\ntask_id: (\S+)/

    module_function

    # The ids of the tasks whose end this conversation shows the model: a
    # look at one that ended (#shows_end?), or its TASK FINISHED note
    # (TaskFinishNote's id, "task-<id>").
    # @return [Array<String>]
    def ended_ids_in(messages)
      Array(messages).flat_map do |message|
        note = message[:note_id].to_s
        next [note.delete_prefix("task-")] if note.start_with?("task-")
        next [] unless message[:role].to_s == "tool_response"

        utf8(message[:content]).split("\n\n---\n\n").filter_map do |block|
          looked = block.match(LOOKED_BLOCK)
          looked[2] if looked && shows_end?(looked[1], block)
        end
      end.uniq
    end

    # Whether +tool+'s +output+ for a task shows the model its end:
    # task_wait's final status or a done_pattern match (D5), task_get's
    # final status (the status alone is enough), any task_stop.
    def shows_end?(tool, output)
      status = output[/^status: (\S+)/, 1]
      final = !status.nil? && status != "running"
      case tool
      when "task_stop" then true
      when "task_get" then final
      when "task_wait" then final || output.match?(/^wait_result: pattern_matched$/)
      else false
      end
    end

    # The ids of every task this conversation started (task_create, a
    # handed-over execute, the user's `!` line past its limit), whatever their status now, oldest first.
    # A native tool_response joins its calls' results with "---".
    # @return [Array<String>]
    def created_ids_in(messages)
      Array(messages).flat_map do |message|
        role = message[:role].to_s
        next [shell_id(message)].compact if role == "user"
        next [] unless role == "tool_response"

        utf8(message[:content]).split("\n\n---\n\n").filter_map do |block|
          block[CREATED_BLOCK, 1] || handed_over_id(block)
        end
      end.uniq
    end

    # The task id a user message names in its SHELL_KEY field.
    # @return [String, nil]
    def shell_id(message)
      return nil unless message[:role].to_s == "user"

      id = message[SHELL_KEY]
      id if id.is_a?(String)
    end

    # The task id of a tool output that started a task, the "[tool]" lead
    # optional (a UI's row has it or not): a task_create's, or an execute's
    # handed_over_id. nil for any other tool or output.
    # @return [String, nil]
    def created_id(tool, text)
      text = utf8(text)
      case tool
      when "task_create" then text[CREATED_OUTPUT, 1]
      when ToolNames::Execute::NAME then handed_over_id(text)
      end
    end

    # The task id an execute's hand-over result names: anchored on its
    # first line (ToolNames::Execute::HANDED_OVER), never a "task_id:" line
    # anywhere, which the command's own output can print. The "[execute]"
    # lead and a "ran as: …" line before it are optional.
    # web/public/task_stop.js has the JS twin (handedOverId).
    # @return [String, nil]
    def handed_over_id(text)
      text = utf8(text)
      text[handed_over_pattern, 1]
    end

    def utf8(text)
      text = text.to_s
      # A regexp raises on bytes that aren't UTF-8 (a command's raw output).
      text.valid_encoding? ? text : text.scrub
    end

    def handed_over_pattern
      @handed_over_pattern ||= /\A#{RAN_AS_LINE}(?:\[#{ToolNames::Execute::NAME}\]\n)?#{Regexp.escape(ToolNames::Execute::HANDED_OVER)} #{ToolNames::Execute::HANDED_OVER_AFTER}[^\n]*\ntask_id: (\S+)/
    end

    private_class_method :handed_over_pattern
  end
end
