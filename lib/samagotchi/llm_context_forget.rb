# frozen_string_literal: true

require "time"
require_relative "tool_response"
require_relative "tool_ids"
require_relative "token_usage"
require_relative "llm_context_edit"
require_relative "llm_context_stale"
require_relative "llm_context_apply"
require_relative "llm_context_view"
require_relative "log"
require_relative "tools/forget_outputs"
require_relative "working_set_steer"

module Samagotchi
  # The one place edits are made (LLMContextBatch), loaded on first use:
  # the test kit loads this file and never stores an edit.
  autoload :LLMContextBatch, File.expand_path("llm_context_batch", __dir__)
  # The forget layer (LLMContextStrategy :forget, experimental): the
  # model's forget_outputs call on the running turn's conversation. A
  # forget saves an LLMContextEdit of kind :forget on each output's entry
  # (through LLMContextBatch), staged (no applied_at); the apply rule
  # (LLMContextApply, run at once by +apply+) then sends the batch at the
  # next request or holds it for the turn's end, and the result says which.
  # A restore takes a forget off (staged or applied); it goes out with the
  # next request.
  #
  # Only the model's own tool outputs, named by their stored ids
  # (ToolIds): never the system prompt, a user message, a steer or a
  # context note (they have no id), never a legacy entry's derived id, and
  # the call stays with its result (only the result's text is stubbed). Per
  # id, refused with a reason:
  # - an output from the last +protect_steps+ steps (the model may still
  #   be working with it);
  # - a read of a file an edit or write touched in those steps
  #   (LLMContextStale.protected_ids), unless the forget keeps some of its
  #   lines (keep): wiping what the model edits against makes it redo the
  #   read (CLM's lesson);
  # - a keep that holds all of the output, an output too small for a stub
  #   to free anything (SMALL), an output already stubbed or forgotten, an
  #   id nothing in context has;
  # - an output the user dropped (WorkingSetSteer): neither forgotten nor
  #   restored by the model, in WorkingSetSteer::Refused's words;
  # - an output of an item the user pinned (+pinned+: WorkingSet.pinned_ids
  #   of the session's pins), in WorkingSetSteer::Refused's words too (a
  #   restore of one is fine: it brings the output back).
  # A read is never restored: reading the file again is its restore, and
  # the file may have changed.
  module LLMContextForget
    BY = "model"
    READ = "read"
    # An output this short (its text after the lead, in chars) frees
    # nothing as a stub ("(forgotten with t41: see its note) [restore: t42]").
    SMALL = 80

    # The turn a forget_outputs call runs in: its conversation (the
    # entries the edits are saved on), its ContextStatus (nil: none) and
    # its stream (+emit+, nil: none), which gets an applied batch's ✂ row
    # (LLMContextNotice); +turn_id+: the Engine turn the run is for
    # (TurnContext#id; nil: none), so a reader tells the running turn's
    # conversation from the last one's (Engine#live_conversation).
    Turn = Data.define(:conversation, :context, :emit, :turn_id) do
      def initialize(emit: nil, turn_id: nil, **fields) = super
    end

    # One output a call may name: its entry, its ToolIds ref, its tool,
    # its text (without the "[name]" lead) and its step; +offset+: what
    # turns a line of its text into the line a keep names (a read's file
    # lines: start_line - 1), +preview+: a read that came back as a big
    # file's head/tail preview (no file lines to keep).
    Output = Data.define(:index, :ref, :name, :body, :step, :offset, :preview) do
      def read? = name == READ

      # The lines a keep may name: [first, last].
      def lines = [offset + 1, offset + body.lines.size]
    end

    module_function

    # Runs a forget_outputs +call+ on +turn+, under the turn's
    # +llm_context+ (LLMContextStrategy::Resolved: its layers and
    # protect_steps). The conversation's last step is the one holding the
    # call (both loops add the model's entry before its calls run).
    # @param apply [#call] → LLMContextApply::Outcome: the apply rule at a
    #   request, on the turn's conversation (KernelLoop#apply_llm_context!)
    # @param pinned [#call, nil] conversation → the ids the user's pins
    #   hold (WorkingSet.pinned_ids), asked only when a forget is asked
    # @return [String] the tool result
    def call(turn, call, llm_context:, apply:, root: Dir.pwd, pinned: nil, now: Time.now.utc.iso8601(3))
      request = Tools::ForgetOutputs.parse(call)
      conversation = turn.conversation

      if request.restore? && request.ids.empty?
        line, restored, refused, batch_id = restore(turn, request.restore, llm_context, now)
        log_record(kind: "restore", restored: restored.map { |output| output.ref.id }, batch: batch_id)
        return [line, *refused_lines(refused)].compact.join("\n")
      end

      return "Error: forget_outputs needs ids to forget (or restore: ids to bring back)" if request.ids.empty?
      if request.note.empty?
        return "Error: forget_outputs needs a note: what you learned from these outputs (facts, file:line, " \
               "what's ruled out, NEXT), since it is all that stays of them"
      end

      pinned_ids = pinned ? pinned.call(conversation) : Set.new
      forgotten, refused, batch_id = forget(conversation, request, llm_context.protect_steps, root, now, pinned_ids)

      restore_line = nil
      restored = []
      restore_refused = {}
      restore_batch_id = nil
      if request.restore?
        line, restored_outputs, restore_refused, restore_batch_id = restore(turn, request.restore, llm_context, now)
        restore_line = line
        restored = restored_outputs.map { |output| output.ref.id }
        batch_id ||= restore_batch_id
      end

      lines = if forgotten.empty?
                ["nothing forgotten"]
              else
                [applied_line(conversation, forgotten, apply.call, llm_context.active_layers)]
              end
      lines << restore_line if restore_line
      lines.concat(refused_lines(restore_refused))
      lines.concat(refused_lines(refused))
      log_record(kind: forgotten.any? ? "forget" : "restore", ids: forgotten, restored: restored, batch: batch_id)
      lines.join("\n")
    end

    # Saves a staged forget on each output +request+ names that may go,
    # through LLMContextBatch (one batch for the call).
    # @return [Array(Array<String>, Hash{String => String}, String)] the ids
    #   forgotten, the refused ones with why and the batch id (nil: nothing
    #   forgotten)
    def forget(conversation, request, protect_steps, root, now, pinned_ids)
      outputs = outputs(conversation)
      last = LLMContextStale.step_count(conversation)
      # The steps before the call's own: protected_ids counts that one too.
      kept_reads = LLMContextStale.protected_ids(conversation, steps: protect_steps.positive? ? protect_steps + 1 : 0,
                                                               root: root)
      refused = {}
      forgotten = request.ids.select do |id|
        why = refusal(conversation, outputs[id], request.keep[id], last, protect_steps, kept_reads, pinned_ids)
        refused[id] = why if why
        why.nil?
      end
      batch_id = nil
      if forgotten.any?
        keep = {}
        keep_offset = {}
        forgotten.each do |id|
          kept = request.keep.fetch(id, [])
          keep[id] = kept
          keep_offset[id] = kept.empty? ? 0 : outputs[id].offset
        end
        result = LLMContextBatch.call(conversation, LLMContextBatch::Request.new(
          ops: [LLMContextBatch::Op.new(kind: :forget, refs: forgotten, keep: keep, keep_offset: keep_offset)],
          note: request.note
        ),
                                      actor: BY, now: now)
        batch_id = result.batch_id
      end
      [forgotten, refused, batch_id]
    end

    # Why +output+ can't go (a String for the result), nil when it can.
    # +last+: the call's own step; the protect_steps steps before it are
    # the model's latest outputs.
    def refusal(conversation, output, keep, last, protect_steps, kept_reads, pinned_ids)
      return "no output with that id in context (ids look like t42)" unless output

      held = LLMContextEdit.on(conversation[output.index])[output.ref.id]
      return WorkingSetSteer::Refused.text(:dropped, by: held.by) if held&.kind == LLMContextEdit::DROP
      return WorkingSetSteer::Refused.text(:pinned_by_user) if pinned_ids.include?(output.ref.id)
      return "already forgotten or stubbed" if held
      if protect_steps.positive? && output.step >= last - protect_steps
        return "from your last #{protect_steps} step#{"s" unless protect_steps == 1}; you may still need it, forget it later"
      end
      return keep_refusal(output, keep) if keep

      if kept_reads.include?(output.ref.id)
        first, = output.lines
        return "a read of a file you edited in your last #{protect_steps} steps; keep the lines you edit against " \
               "(keep: [\"#{output.ref.id}:#{first}-#{first + 20}\"]) or forget it later"
      end
      return "too small: its stub would free nothing" if output.body.length <= SMALL

      nil
    end

    # Why +keep+ can't be kept of +output+, nil when it can: a preview has
    # no file lines, a range must fall in the output's lines, and some of
    # it must go.
    def keep_refusal(output, keep)
      return "a preview of a big file: keep needs its lines; read a range of it instead" if output.preview

      first, last = output.lines
      outside = keep.reject { |from, to| from <= last && to >= first }
      unless outside.empty?
        shown = outside.map { |from, to| "#{from}-#{to}" }.join(", ")
        return "keep #{shown} is outside its lines (#{first}-#{last}#{", the file's" if output.read?})"
      end
      kept = keep.flat_map { |from, to| ([from, first].max..[to, last].min).to_a }.uniq.size
      return "keep holds all of it; nothing to forget" if kept >= last - first + 1

      nil
    end

    # Takes the forgets of +ids+ off: any that hasn't reached the prompt
    # yet, and one that has unless it is a read's (reading the file again
    # is its restore). The next request sends them whole, whatever the
    # apply rule (the model wants the text now), so the context estimate
    # starts over (ContextStatus#edited!).
    # @return [Array(String, Array<Output>, Hash{String => String}, String)]
    #   the line (nil: nothing restored), the outputs restored, the refused
    #   ones with why and the batch id (nil: nothing restored)
    def restore(turn, ids, llm_context, now)
      conversation = turn.conversation
      outputs = outputs(conversation)
      restorable = []
      refused = {}
      sent = false
      restored = []
      ids.each do |id|
        output = outputs[id]
        edit = output && LLMContextEdit.on(conversation[output.index])[id]
        if edit&.kind == LLMContextEdit::DROP
          # The user's (or a plugin's): only its maker takes it back
          # (/working-set undrop), named by who made it.
          refused[id] = WorkingSetSteer::Refused.text(:dropped, by: edit.by)
        elsif edit.nil? || edit.kind != :forget
          refused[id] = "not forgotten"
        elsif output.read? && edit.applied?
          refused[id] = "a read: read the file again instead (it may have changed)"
        else
          restorable << id
          restored << output
          sent ||= edit.applied?
        end
      end
      batch_id = nil
      if restorable.any?
        result = LLMContextBatch.call(conversation, LLMContextBatch::Request.new(
          ops: [LLMContextBatch::Op.new(kind: :restore, refs: restorable)], note: ""
        ),
                                      actor: BY, now: now)
        batch_id = result.batch_id
      end
      line = restored.empty? ? nil : restored_line(turn, restored, sent, llm_context)
      [line, restored, refused, batch_id]
    end

    def restored_line(turn, restored, sent, llm_context)
      ids = restored.map { |output| output.ref.id }.join(", ")
      return "restored #{ids}: its stub was never sent" unless sent

      turn.context&.edited!
      view = LLMContextView.new(strategy: llm_context.active_layers)
      tail = LLMContextView.chars(view.messages(turn.conversation)[restored.map(&:index).min..])
      "restored #{ids}: the next request sends it whole again, now whatever llm_context.apply says (the server " \
        "reads the #{k(tail)} from it on again)"
    end

    # Every output in +conversation+ a stored id names and that pairs with
    # its call for sure (LLMContextStale.paired_runs), by id.
    # @return [Hash{String => Output}]
    def outputs(conversation)
      LLMContextStale.paired_runs(conversation).each_with_object({}) do |run, found|
        next if run.ref.derived?

        name = run.call[:name].to_s
        body = run.text.sub(ToolResponse::LEAD, "")
        found[run.ref.id] = Output.new(index: run.index, ref: run.ref, name: name, body: body, step: run.step,
                                       offset: name == READ ? read_offset(run.call) : 0,
                                       preview: name == READ && LLMContextStale.partial?(body))
      end
    end

    # A read's first line, less one (start_line; 1 without one).
    def read_offset(call)
      first = Integer(call[:start_line].to_s.strip, 10)
      first.positive? ? first - 1 : 0
    rescue ArgumentError, TypeError
      0
    end

    # What the apply rule did with the batch the forgotten ids are in.
    def applied_line(conversation, forgotten, outcome, layers)
      ids = forgotten.join(", ")
      applied = outcome.applied.map(&:id)
      if forgotten.all? { |id| applied.include?(id) }
        return "forgot #{ids}: applied, the next request sends the stubs (#{frees(outcome.freed_chars)}; the " \
               "server reads the #{k(outcome.tail_chars)} after them again)"
      end

      freed, = LLMContextApply.weigh(conversation, layers: layers, edits: staged(conversation))
      "forgot #{ids}: staged until the turn ends (the staged stubs: #{frees(freed)} then)"
    end

    # The edits saved unapplied, as [entry index, edit] pairs (a whole
    # entry's too).
    def staged(conversation)
      conversation.each_with_index.flat_map do |entry, index|
        next [] unless entry[:edits].is_a?(Hash)

        LLMContextEdit.on(entry).values.reject(&:applied?).map { |edit| [index, edit] }
      end
    end

    # One structured log record per forget call (the llm_context_apply
    # line's shape): the kinds of edits that were made, the ids and the
    # batch they belong to.
    def log_record(kind:, ids: [], restored: [], batch: nil)
      fields = { kind: kind, by: BY }
      fields[:ids] = ids.join(",") if ids.any?
      fields[:restored] = restored.join(",") if restored.any?
      fields[:batch] = batch if batch
      Log.info(:model, "llm_context_edit", **fields)
    end

    def refused_lines(refused)
      return [] if refused.empty?

      ["not done:"] + refused.map { |id, why| "- #{id}: #{why}" }
    end

    def frees(chars) = chars.positive? ? "frees #{k(chars)}" : "frees nothing, the stubs are as long"

    # "12.4k tokens", chars/4.
    def k(chars)
      tokens = (chars / TokenUsage::CHARS_PER_TOKEN).ceil
      tokens >= 1000 ? format("%.1fk tokens", tokens / 1000.0) : "#{tokens} tokens"
    end

    private_class_method :forget, :restore, :refusal, :keep_refusal, :restored_line, :read_offset, :applied_line, :staged,
                         :refused_lines, :frees, :k, :log_record
  end
end
