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
require_relative "cache_confirm"
require_relative "llm_context_refs"
require_relative "llm_context_listing"

module Samagotchi
  # The one place edits are made (LLMContextBatch), loaded on first use:
  # the test kit loads this file and never stores an edit.
  autoload :LLMContextBatch, File.expand_path("llm_context_batch", __dir__)
  # The forget layer (LLMContextStrategy :forget, experimental): the
  # model's forget_outputs call on the running turn's conversation. A
  # forget saves an LLMContextEdit of kind :forget on each output's entry
  # (through LLMContextBatch), staged (no applied_at); the apply rule
  # (LLMContextApply, run at once by +apply+) then sends the batch at the
  # next request or holds it for the turn's end, and the result says which
  # (under hard_edge a model forget is never held).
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
    # +tally+: the turn's wipe count (Tally), shared by the turn's calls and
    # its plugins' edits.
    Turn = Data.define(:conversation, :context, :emit, :turn_id, :tally) do
      def initialize(emit: nil, turn_id: nil, tally: nil, **fields)
        super(**fields, emit: emit, turn_id: turn_id, tally: tally || Tally.new(started_chars: nil, batches: []))
      end
    end

    # What one turn's edits have stopped sending, for the check of a big
    # wipe (LLMContextBatch::Guard.wipe?): what the view sent when the
    # turn's first counted edit came (+started_chars+, set then) and the
    # batches counted (a restored one counts no more: its edits are gone).
    # Counted: a plugin's edits (LLMContextPlugin, which asks) and a
    # participant's turn's forgets (#forget, which refuses). The agent's
    # forgets in any other turn are free, so they are left out: else a big
    # one would make a plugin's small edit after it ask.
    Tally = Struct.new(:started_chars, :batches, keyword_init: true)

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
    # A call names outputs (ids), whole steps (steps) and old answers (an
    # entry's ref in ids, "#31:9c1e"): one LLMContextBatch call, one batch,
    # one note; list: answers LLMContextListing instead; dry_run: what it
    # would do, nothing saved. A forget never asks, however big; in a
    # participant's turn one that would stop sending more than half of what
    # the turn sent at its first forget is refused (see #forget).
    # @param apply [#call] → LLMContextApply::Outcome: the apply rule at a
    #   request, on the turn's conversation (ToolHost#apply_llm_context!)
    # @param pinned [#call, nil] conversation → the ids the user's pins
    #   hold (WorkingSet.pinned_ids), asked only when a forget is asked
    # @param turn_context [TurnContext, nil] the call's turn (whether a
    #   participant wrote it; nil: the owner's)
    # @return [String] the tool result
    def call(turn, call, llm_context:, apply:, root: Dir.pwd, pinned: nil, now: Time.now.utc.iso8601(3),
             turn_context: nil)
      request = Tools::ForgetOutputs.parse(call)
      conversation = turn.conversation
      return list(conversation, request, llm_context) if request.list

      if request.restore? && !request.forget?
        line, restored, refused, batch_id = restore(turn, request.restore, llm_context, now, dry_run: request.dry_run)
        log_record(kind: "restore", restored: restored, batch: batch_id) unless request.dry_run
        return [line, *refused_lines(refused)].compact.join("\n")
      end

      return "Error: forget_outputs needs ids to forget (or restore: ids to bring back)" unless request.forget?
      if request.note.empty?
        return "Error: forget_outputs needs a note: what you learned from these outputs (facts, file:line, " \
               "what's ruled out, NEXT), since it is all that stays of them"
      end

      pinned_ids = pinned ? pinned.call(conversation) : Set.new
      plan = plan(conversation, request, llm_context.protect_steps, root, pinned_ids)
      forgotten = forget(turn, plan, request, llm_context, now, turn_context)
      return dry_with_restore(turn, forgotten, request, llm_context, now) if forgotten.is_a?(String)

      restore_line = nil
      restored = []
      restore_refused = {}
      if request.restore?
        restore_line, restored, restore_refused, restore_batch_id = restore(turn, request.restore, llm_context, now)
        forgotten = forgotten.with(batch_id: forgotten.batch_id || restore_batch_id)
      end

      lines = if forgotten.refs.empty?
                ["nothing forgotten"]
              else
                forgotten_lines(conversation, forgotten, apply.call, llm_context.active_layers)
              end
      lines << restore_line if restore_line
      lines.concat(refused_lines(restore_refused))
      lines.concat(refused_lines(forgotten.refused))
      log_record(kind: forgotten.refs.any? ? "forget" : "restore", ids: forgotten.refs, restored: restored,
                 batch: forgotten.batch_id)
      lines.join("\n")
    end

    # What a forget call may save: the refs that passed (outputs, then
    # steps, then whole entries, in one batch), the refused ones with why,
    # the kept lines and how many of each kind.
    Plan = Data.define(:refs, :refused, :keep, :keep_offset, :counts)
    # What a forget call saved: its refs (nothing on a dry run), the
    # refused ones, the batch id, the chars it frees and the tail (weighed
    # before the save) and how many of each kind.
    Forgotten = Data.define(:refs, :refused, :batch_id, :freed_chars, :tail_chars, :counts)

    # list: the turn's conversation as rows (LLMContextListing); it answers
    # alone.
    def list(conversation, request, llm_context)
      text = LLMContextListing.call(conversation, layers: llm_context.active_layers,
                                                  turn: request.list == :all ? nil : request.list)
      request.forget? || request.restore? ? "#{text}\n#{LIST_ALONE}" : text
    end
    LIST_ALONE = "(list answers alone: nothing was forgotten or restored; call again without list)"
    # An entry or batch ref passed in steps:.
    NOT_A_STEP = "not a step: steps takes an output's id (t41) or step:t41; pass an answer's ref (#57:3fa2) in ids"

    # Checks each ref the call names: an output by today's rules
    # (#refusal), a step by the protect_steps rule, its reads and pins and
    # the Guard's (no part edited already), an entry by the Guard's (the
    # model's old answers only, never the newest). An output of a step the
    # call names goes with its step.
    # @return [Plan]
    def plan(conversation, request, protect_steps, root, pinned_ids)
      outputs = outputs(conversation)
      last = LLMContextStale.step_count(conversation)
      # The steps before the call's own: protected_ids counts that one too.
      kept_reads = LLMContextStale.protected_ids(conversation, steps: protect_steps.positive? ? protect_steps + 1 : 0,
                                                               root: root)
      refused = {}
      steps = request.steps.filter_map do |ref|
        target = LLMContextRefs.resolve(conversation, ref)
        why = if !ref.start_with?(Tools::ForgetOutputs::STEP_PREFIX) then NOT_A_STEP
              elsif target.is_a?(LLMContextRefs::Refusal) then target.why
              else step_refusal(conversation, target, last, protect_steps, kept_reads, pinned_ids)
              end
        why ? (refused[ref] = why) && nil : target
      end
      in_steps = steps.flat_map { |step| step.results.map(&:last) }.to_set
      ids = request.ids.reject { |id| in_steps.include?(id) }.select do |id|
        why = refusal(conversation, outputs[id], request.keep[id], last, protect_steps, kept_reads, pinned_ids)
        refused[id] = why if why
        why.nil?
      end
      entries = request.entries.select do |ref|
        target = LLMContextRefs.resolve(conversation, ref)
        why = target.is_a?(LLMContextRefs::Entry) ? LLMContextBatch::Guard.refusal(conversation, target) : target.why
        refused[ref] = why if why
        why.nil?
      end
      keep = ids.to_h { |id| [id, request.keep.fetch(id, [])] }
      keep_offset = ids.to_h { |id| [id, keep[id].empty? ? 0 : outputs[id].offset] }
      Plan.new(refs: ids + steps.map(&:ref) + entries, refused: refused, keep: keep, keep_offset: keep_offset,
               counts: { outputs: ids.size, steps: steps.size, answers: entries.size })
    end

    # Why the step +target+ can't go, nil when it can: from the last
    # protect_steps steps (as an output), one of its results pinned or
    # held by the protect_steps rule's reads, or a part edited already
    # (LLMContextBatch::Guard.refusal). The small-output rule is an
    # output's only.
    def step_refusal(conversation, target, last, protect_steps, kept_reads, pinned_ids)
      step = LLMContextStale.step_count(conversation[0..target.model])
      if protect_steps.positive? && step >= last - protect_steps
        return "from your last #{protect_steps} step#{"s" unless protect_steps == 1}; you may still need it, forget it later"
      end

      why = LLMContextBatch::Guard.refusal(conversation, target)
      return why if why

      ids = target.results.map(&:last)
      return WorkingSetSteer::Refused.text(:pinned_by_user) if ids.any? { |id| pinned_ids.include?(id) }
      if ids.any? { |id| kept_reads.include?(id) }
        return LLMContextBatch::Refused.text(:step_read, steps: "#{protect_steps} step#{"s" unless protect_steps == 1}")
      end

      nil
    end

    # Saves +plan+'s refs as one staged forget batch (LLMContextBatch). In
    # a participant's turn it is weighed first (a dry run) and refused when
    # the turn's forgets would stop sending more than half of what it sent
    # at its first forget: a participant must not talk the owner's agent out
    # of its work. Any other turn's is not weighed: it covers only the
    # model's own work, shows its row and can be restored. A dry run
    # (+request+'s) saves nothing.
    # @return [Forgotten, String] what was saved, or the whole answer (a
    #   dry run, a refused wipe)
    def forget(turn, plan, request, llm_context, now, turn_context)
      none = Forgotten.new(refs: [], refused: plan.refused, batch_id: nil, freed_chars: 0, tail_chars: 0,
                           counts: plan.counts)
      return none if plan.refs.empty? && !request.dry_run
      return ["nothing to forget", *refused_lines(plan.refused)].join("\n") if plan.refs.empty?

      conversation = turn.conversation
      layers = llm_context.active_layers
      batch = lambda do |dry_run|
        LLMContextBatch.call(conversation, LLMContextBatch::Request.new(
          ops: [LLMContextBatch::Op.new(kind: :forget, refs: plan.refs, keep: plan.keep, keep_offset: plan.keep_offset)],
          note: request.note, dry_run: dry_run
        ),
                             actor: BY, now: now,
                             weigh: ->(pairs) { LLMContextApply.weigh(conversation, layers: layers, edits: pairs) })
      end
      participant = turn_context&.participant?
      if participant || request.dry_run
        trial = batch.call(true)
        wipe = participant && wipe?(turn, trial, layers, now)
        refused = plan.refused.merge(trial.refused.to_h { |item| [item.id, item.why] })
        return dry_line(plan, trial, wipe, refused) if request.dry_run

        if wipe
          Log.info(:model, "llm_context_edit", kind: "forget", by: BY, why: "wipe", refused: plan.refs.size)
          answer = LLMContextBatch::Refused.text(:wipe_not_here, where: LLMContextBatch::Refused.text(:participant))
          return [answer, *refused_lines(refused)].join("\n")
        end
      end

      result = batch.call(false)
      turn.tally.batches << result.batch_id if participant
      Forgotten.new(refs: result.stored, refused: plan.refused.merge(result.refused.to_h { |item| [item.id, item.why] }),
                    batch_id: result.batch_id, freed_chars: result.freed_chars, tail_chars: result.tail_chars,
                    counts: plan.counts)
    end

    # Whether +trial+ (a weighed forget) with the turn's counted edits
    # would stop sending more than half of what the turn sent at the first.
    def wipe?(turn, trial, layers, now)
      tally = turn.tally
      tally.started_chars ||= LLMContextView.chars(LLMContextView.new(strategy: layers).messages(turn.conversation))
      LLMContextBatch::Guard.wipe?(started: tally.started_chars,
                                   stopped: stopped_chars(turn.conversation, layers, tally.batches, trial.places, now))
    end

    # What the turn's counted edits stop sending, in chars: the view of
    # +conversation+ without the edits of the turn's +batches+, less the
    # view with them and the new +places+ applied. Public: a plugin's wipe
    # count is the same (LLMContextPlugin).
    def stopped_chars(conversation, layers, batches, places, now)
      view = LLMContextView.new(strategy: layers)
      without = conversation.dup
      with = conversation.dup
      conversation.each_with_index do |entry, index|
        own = LLMContextEdit.on(entry).values.select { |edit| edit.batch && batches.include?(edit.batch) }
        next if own.empty?

        without[index] = entry.dup
        with[index] = entry.dup
        own.each do |edit|
          LLMContextEdit.remove(without[index], edit.id)
          LLMContextEdit.store(with[index], edit.with(applied_at: edit.applied_at || now))
        end
      end
      places.each do |index, edit|
        with[index] = with[index].dup if with[index].equal?(conversation[index])
        LLMContextEdit.store(with[index], edit.with(applied_at: now))
      end
      LLMContextView.chars(view.messages(without)) - LLMContextView.chars(view.messages(with))
    end

    # "turn 4", "turns 1–6": the turns the built edits reach (a
    # plugin's card says them: LLMContextPlugin).
    def turns_words(conversation, places)
      numbers = LLMContextListing.turn_numbers(conversation)
      reached = places.map { |index, _| numbers[index] }.uniq.minmax
      reached.first == reached.last ? "turn #{reached.first}" : "turns #{reached.first}–#{reached.last}"
    end

    # A dry run's answer: what the call would forget, what it frees and
    # what a send now would read again; nothing saved. +wipe+: too big for
    # the participant's turn it is in.
    def dry_line(plan, trial, wipe, refused)
      line = "dry run, nothing saved: would forget #{LLMContextBatch::Guard.what(**plan.counts)} · " \
             "frees ~#{tokens(trial.freed_chars)} tokens · now it would read #{tokens(trial.tail_chars)} again"
      if wipe
        line = "#{line}\nit would stop sending more than half of what this turn sent at its first forget: " \
               "refused in a participant's turn; forget less in one call"
      end
      [line, *refused_lines(refused)].join("\n")
    end

    # The answer of a saved forget: today's line for outputs alone; with
    # steps or answers, what it forgot, its batch and what it frees, then
    # whether it goes with the next request or waits for the turn's end.
    def forgotten_lines(conversation, forgotten, outcome, layers)
      counts = forgotten.counts
      return [applied_line(conversation, forgotten.refs, outcome, layers)] if (counts[:steps] + counts[:answers]).zero?

      head = "forgot #{LLMContextBatch::Guard.what(**counts)} (#{forgotten.batch_id}) · frees " \
             "~#{tokens(forgotten.freed_chars)} tokens"
      if outcome.applied.any? { |edit| edit.batch == forgotten.batch_id }
        [head, "applied: the next request sends it; it reads #{tokens(outcome.tail_chars)} again"]
      else
        [head, "#{HELD}: now it would read #{tokens(forgotten.tail_chars)} again"]
      end
    end

    # What a held forget waits for: the turn's end. (hard_edge, which never
    # applies there, holds no model forget; without context.status it acts
    # as payoff.)
    HELD = "staged until the turn ends"

    # "14k", "8.2k" from chars.
    def tokens(chars) = CacheConfirm.size_text((chars / TokenUsage::CHARS_PER_TOKEN).ceil)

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

    # Takes the forgets +refs+ name off: an output's id by today's rules
    # (any forget that hasn't reached the prompt yet, and one that has
    # unless it is a read's: reading the file again is its restore); a step,
    # an entry or a whole batch when every edit it covers is the model's own
    # forget (LLMContextBatch::Guard.restore_refusal), restored whole, a
    # read in it too. The next request sends them whole, whatever the apply
    # rule (the model wants the text now), so the context estimate starts
    # over (ContextStatus#edited!). +dry_run+: what it would restore,
    # nothing taken off.
    # @return [Array(String, Array<String>, Hash{String => String}, String)]
    #   the line (nil: nothing restored), the refs restored, the refused
    #   ones with why and the batch id (nil: nothing restored)
    def restore(turn, refs, llm_context, now, dry_run: false)
      conversation = turn.conversation
      outputs = outputs(conversation)
      restorable = []
      refused = {}
      refs.each do |ref|
        why = if ref.match?(/\At\d+\z/)
                output_restore_refusal(conversation, outputs[ref], ref)
              else
                target = LLMContextRefs.resolve(conversation, ref)
                target.is_a?(LLMContextRefs::Refusal) ? target.why : LLMContextBatch::Guard.restore_refusal(conversation, target)
              end
        why ? refused[ref] = why : restorable << whole_batch(conversation, outputs[ref], ref)
      end
      return [nil, [], refused, nil] if restorable.empty?

      result = LLMContextBatch.call(conversation, LLMContextBatch::Request.new(
        ops: [LLMContextBatch::Op.new(kind: :restore, refs: restorable)], note: "", dry_run: dry_run
      ),
                                    actor: BY, now: now)
      result.refused.each { |item| refused[item.id] = item.why }
      restored = result.restored
      if dry_run && restored.any?
        return ["dry run, nothing saved: would restore #{restored_names(conversation, restored, result.taken)}", restored,
                refused, nil]
      end

      line = restored.empty? ? nil : restored_line(turn, restored, result.taken, llm_context)
      [line, restored, refused, result.batch_id]
    end

    # +answer+, the forget's whole answer; on a dry run that also restores,
    # what it would restore after it: "would restore b3f9a (2 steps)".
    def dry_with_restore(turn, answer, request, llm_context, now)
      return answer unless request.dry_run && request.restore?

      line, _restored, refused, = restore(turn, request.restore, llm_context, now, dry_run: true)
      [answer, line&.delete_prefix("dry run, nothing saved: "), *refused_lines(refused)].compact.join("\n")
    end

    # Why the output +id+'s forget can't be taken off by the model, nil
    # when it can.
    def output_restore_refusal(conversation, output, id)
      edit = output && LLMContextEdit.on(conversation[output.index])[id]
      # The user's (or a plugin's): only its maker takes it back
      # (/working-set undrop), named by who made it.
      return WorkingSetSteer::Refused.text(:dropped, by: edit.by) if edit&.kind == LLMContextEdit::DROP
      return "not forgotten" if edit.nil? || edit.kind != :forget
      return "a read: read the file again instead (it may have changed)" if output.read? && edit.applied?

      nil
    end

    # The ref a restore of +ref+ takes off: an output whose forget's batch
    # also holds a SELF edit (steps or answers) brings the whole batch back
    # (design 7: whole batch or the safe form), else +ref+ itself.
    def whole_batch(conversation, output, ref)
      edit = output && LLMContextEdit.on(conversation[output.index])[ref]
      return ref unless edit&.batch

      selves = conversation.any? do |entry|
        LLMContextEdit.on(entry)[LLMContextEdit::SELF]&.batch == edit.batch
      end
      selves ? edit.batch : ref
    end

    # The restored refs, a batch with what it held: "b3f9a (3 steps)".
    def restored_names(conversation, restored, taken)
      restored.map do |ref|
        own = taken.select { |_, edit| edit&.batch == ref }
        own.empty? ? ref : "#{ref} (#{LLMContextBatch::Guard.what(**batch_counts(conversation, own))})"
      end.join(", ")
    end

    # The steps, outputs and answers of one batch's +pairs+ ([index, edit]),
    # counted as the notice groups them (LLMContextNotice.group_items): a
    # step is a model entry with the SELF edit, or, beside such steps, one
    # whose every result the batch holds (a forget's first step).
    def batch_counts(conversation, pairs)
      selves = pairs.select { |_, edit| edit.id == LLMContextEdit::SELF }.map(&:first)
      steps = selves.select { |index| LLMContextView.step?(conversation[index]) }
      answers = selves.size - steps.size
      held = pairs.reject { |_, edit| edit.id == LLMContextEdit::SELF }.to_set { |_, edit| edit.id }
      outputs = 0
      pairs.each do |index, edit|
        next if edit.id == LLMContextEdit::SELF

        model = result_step(conversation, index)
        next if model && steps.include?(model)

        whole = model && steps.any? && LLMContextView.step_results(conversation, model)
                                                    .flat_map { |at| ToolIds.refs_at(conversation, at).map(&:id) }
                                                    .all? { |id| held.include?(id) }
        whole ? steps << model : outputs += 1
      end
      { outputs: outputs, steps: steps.size, answers: answers }
    end

    # The step model entry +index+ (a tool response) answers, nil for none.
    def result_step(conversation, index)
      return nil unless conversation[index][:role].to_s == "tool_response"

      model = index - 1
      model -= 1 while model.positive? && conversation[model][:role].to_s == "tool_response"
      model >= 0 && LLMContextView.step?(conversation[model]) ? model : nil
    end

    def restored_line(turn, restored, taken, llm_context)
      ids = restored_names(turn.conversation, restored, taken)
      return "restored #{ids}: its stub was never sent" unless taken.any? { |_, edit| edit&.applied? }

      turn.context&.edited!
      view = LLMContextView.new(strategy: llm_context.active_layers)
      tail = LLMContextView.chars(view.messages(turn.conversation)[taken.map(&:first).min..])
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
      "forgot #{ids}: #{HELD} (the staged stubs: #{frees(freed)} then)"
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

    private_class_method :list, :plan, :step_refusal, :forget, :dry_line, :forgotten_lines,
                         :tokens, :restore, :output_restore_refusal, :refusal, :keep_refusal, :restored_line,
                         :whole_batch, :restored_names, :dry_with_restore, :batch_counts, :result_step,
                         :read_offset, :applied_line, :staged, :refused_lines, :frees, :k, :log_record
  end
end
