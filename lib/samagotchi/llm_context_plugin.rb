# frozen_string_literal: true

require "time"
require_relative "answered_model"
require_relative "llm_context_batch"
require_relative "llm_context_edit"
require_relative "llm_context_refs"
require_relative "llm_context_apply"
require_relative "llm_context_forget"
require_relative "llm_context_listing"
require_relative "llm_context_notice"
require_relative "llm_context_stale"
require_relative "llm_context_view"
require_relative "llm_context_side"
require_relative "log"
require_relative "working_set_steer"

module Samagotchi
  # A plugin's edits of what a session's conversation sends to the model
  # (messages-edit P5, design 3–7): what ctx.conversation does
  # (Plugin::Conversation) once its caller found where the call lands
  # (a Place: the Engine's #plugin_conversation_place, the test kit's).
  #
  # - #rows: the entries a plugin may name, as the agent's list counts them
  #   (LLMContextListing), plus each one's text: for a hidden or masked
  #   entry what the model reads (LLMContextView.side), never the original.
  # - #edit: drops and replaces through LLMContextBatch, as "plugin:NAME",
  #   always on (never staged). The plugin rules first
  #   (LLMContextBatch::Guard.plugin_refusal: what holds another's drop or
  #   replace is theirs), then the asks: an entry that is not the model's or
  #   a tool's (rule llm-context-edit), and the big wipe (more than half of
  #   what the model is sent, counted with the turn's other plugin edits;
  #   the agent's forgets don't count: LLMContextForget::Tally). A dry run
  #   asks nothing and saves nothing.
  # - #restore: its own edits only (Guard.plugin_restore_refusal).
  #
  # In a turn (Place#where :turn) the edits go on the turn's own copy (the
  # next request sends them) with the turn's ✂ row; elsewhere (:stored, a
  # command between turns, an after_turn hook) on a copy of the stored
  # conversation that Place#commit puts in place. One structured record per
  # change: llm_context_edit / llm_context_restore (via "plugin").
  module LLMContextPlugin
    # Where a call lands: +where+ :turn (the running turn's own copy,
    # edited in place) or :stored (the session's stored messages: edited on
    # a copy, put in place by +commit+, called with the new list);
    # +layers+ the strategy's; +guard+ the LLMContextBatch::Guard that asks
    # (nil: nobody is asked, an ask is refused); +turn_context+ the running
    # turn's (nil between turns); +emit+ the turn's stream (the ✂ row);
    # +tally+ the turn's LLMContextForget::Tally (the wipe count of
    # its plugins' edits; a fresh one between turns); +turn_id+ and
    # +model+ for the log; +notice+ (:stored) is called with the list after
    # the commit and the LLMContextBatch::Result once a change is in place:
    # its ✂ row between turns (Engine#announce_stored_edit; nil: none).
    Place = Data.define(:where, :conversation, :layers, :guard, :turn_context, :emit, :tally, :commit, :turn_id, :model,
                        :notice) do
      def initialize(guard: nil, turn_context: nil, emit: nil, commit: nil, turn_id: nil, model: nil, notice: nil,
                     tally: LLMContextForget::Tally.new(batches: []), **fields) = super

      def turn? = where == :turn
    end

    # One entry a plugin may name: its +ref+ (LLMContextRefs), +kind+
    # (:tool_result, :step, :answer, :message: a message of the user's, a
    # another person's or a peer's, a note), its turn's number, its own size
    # and the tail (what the server reads again from it on) in tokens, its
    # +state+ (the agent's list's words: "sent", "dropped by loop-guard
    # (b3f9)"…), its +text+ (what the model reads, for a hidden or masked
    # entry) and +tool+ (a tool result's or a step's tool name, else nil).
    Row = Data.define(:ref, :kind, :turn, :tokens, :tail_tokens, :state, :text, :tool)

    # What a call did: its batch id (nil when nothing was saved), the refs
    # saved and restored, the refused ones ([{ref:, why:}]), the tokens its
    # edits free and the tail they make the server read again, whether it
    # was a dry run, and the cost in words (LLMContextBatch::Guard.cost_sentence).
    Done = Data.define(:batch, :stored, :restored, :refused, :freed_tokens, :tail_tokens, :dry_run, :cost) do
      def dry_run? = dry_run

      # Whether something was saved (a dry run: would be).
      def changed? = !(stored.empty? && restored.empty?)
    end

    # The ops a plugin may ask for (a forget is the agent's; a restore is
    # #restore).
    OPS = %i[drop replace].freeze
    KINDS = %i[tool_result step answer message].freeze
    VIA = "plugin"

    module_function

    # @param kind [Symbol, nil] one of KINDS, nil for all
    # @return [Array<Row>] in the conversation's order
    def rows(place, kind: nil)
      raise ArgumentError, "kind: one of #{KINDS.join(", ")}" unless kind.nil? || KINDS.include?(kind)

      conversation = place.conversation
      sent = LLMContextView.new(strategy: place.layers).messages(conversation)
      sizes = sent.map { |entry| LLMContextView.chars([entry]) }
      tails = LLMContextListing.suffix_sums(sizes)
      turns = LLMContextListing.turn_numbers(conversation)
      side = LLMContextView.side(conversation)
      row = lambda do |ref, row_kind, index, chars, edit, text, tool|
        Row.new(ref: ref, kind: row_kind, turn: turns[index], tokens: LLMContextBatch::List.tokens(chars),
                tail_tokens: LLMContextBatch::List.tokens(tails[index]), state: LLMContextListing.state(edit),
                text: text, tool: tool)
      end
      side_runs = LLMContextStale.paired_runs(side).to_h { |run| [run.ref.id, run.text] }
      found = []
      LLMContextStale.paired_runs(conversation).each do |run|
        next if run.ref.derived?

        edit = LLMContextEdit.on(conversation[run.index])[run.ref.id]
        text = side[run.index].equal?(conversation[run.index]) ? run.text : side_runs.fetch(run.ref.id, "")
        found << [run.index, 1, row.call(run.ref.id, :tool_result, run.index, run.text.length, edit, text, run.call[:name])]
      end
      conversation.each_with_index do |entry, index|
        role = entry[:role].to_s
        next if role == "tool_response" || (role == "system" && index.zero?)

        own = LLMContextEdit.on(entry)[LLMContextEdit::SELF]
        text = LLMContextRefs.text(side[index])
        if LLMContextView.step?(entry)
          ref = LLMContextRefs.step_ref(conversation, index)
          tool = LLMContextStale.calls(entry).map { |_id, call| call[:name] }.join(", ")
          found << [index, 0, row.call(ref, :step, index, LLMContextView.chars([entry.except(LLMContextView::LEFT_OUT)]), own, text, tool)] if ref
        elsif role == "model"
          next if text.strip.empty? && LLMContextRefs.text(entry).strip.empty?

          found << [index, 0, row.call(LLMContextRefs.entry_ref(conversation, index), :answer, index, sizes_of(entry), own, text, nil)]
        else
          found << [index, 0, row.call(LLMContextRefs.entry_ref(conversation, index), :message, index, sizes_of(entry), own, text, nil)]
        end
      end
      found = found.sort_by { |index, order, _| [index, order] }.map(&:last)
      kind ? found.select { |each| each.kind == kind } : found
    end

    # A plugin's drops and replaces (+ops+: [{op: :drop | :replace, refs: [...] or ref:, text:}]).
    # @param actor [String] "plugin:NAME"
    # @return [Done]
    # @raise [ArgumentError] an op that isn't one, a replace without its text, no note for a replace
    def edit(place, ops, note:, actor:, dry_run: false, now: Time.now.utc.iso8601(3))
      request = request(ops, note)
      conversation = place.conversation
      refused = []
      asks = []
      kept_ops = request.ops.filter_map do |op|
        refs = op.refs.reject do |ref|
          target = LLMContextRefs.resolve(conversation, ref)
          next false if target.is_a?(LLMContextRefs::Refusal) # LLMContextBatch words it

          why = target.is_a?(LLMContextRefs::Batch) ? LLMContextRefs::WORDS[:no_output] : LLMContextBatch::Guard.plugin_refusal(conversation, target, actor)
          asks << target if why == :ask
          refused << { ref: ref, why: why } if why.is_a?(String)
          why.is_a?(String)
        end
        op.with(refs: refs) unless refs.empty?
      end
      return done(nil, refused, dry_run, place) if kept_ops.empty?

      request = request.with(ops: kept_ops)
      weigh = ->(pairs) { LLMContextApply.weigh(conversation, layers: place.layers, edits: pairs) }
      trial = LLMContextBatch.call(conversation, request.with(dry_run: true), actor: actor, now: now, weigh: weigh)
      refused += trial.refused.map { |item| { ref: item.id, why: item.why } }
      return done(trial, refused, true, place) if dry_run || !trial.stored?

      answer = asked(place, request, trial, asks, actor)
      return done(nil, refused + trial.stored.map { |ref| { ref: ref, why: answer } }, false, place) if answer

      result, after = save(place, request, actor, now, weigh, trial.places.map(&:first))
      place.tally.batches << result.batch_id
      noticed(place, after, result)
      log("llm_context_edit", place, actor, result, refs: result.stored, freed: result.freed_chars, tail: result.tail_chars)
      done(result, refused + result.refused.map { |item| { ref: item.id, why: item.why } }, false, place)
    end

    # A plugin's restore of its own edits: batch ids or refs of what they cover.
    # @return [Done]
    def restore(place, refs, actor:, now: Time.now.utc.iso8601(3))
      refs = Array(refs).map(&:to_s)
      raise ArgumentError, "restore: a batch id or ref" if refs.empty? || refs.any?(&:empty?)

      conversation = place.conversation
      refused = []
      kept = refs.reject do |ref|
        target = LLMContextRefs.resolve(conversation, ref)
        why = target.is_a?(LLMContextRefs::Refusal) ? target.why : LLMContextBatch::Guard.plugin_restore_refusal(conversation, target, actor)
        refused << { ref: ref, why: why } if why
        why
      end
      return done(nil, refused, false, place) if kept.empty?

      request = LLMContextBatch::Request.new(ops: [LLMContextBatch::Op.new(kind: :restore, refs: kept)], note: "")
      trial = LLMContextBatch.call(conversation, request.with(dry_run: true), actor: actor, now: now)
      result, after = save(place, request, actor, now, nil, trial.taken.map(&:first))
      first = result.taken.map(&:first).min
      tail = first ? LLMContextView.chars(LLMContextView.new(strategy: place.layers).messages(after)[first..]) : 0
      log("llm_context_restore", place, actor, result, refs: result.restored, tail: tail)
      noticed(place, after, result.with(tail_chars: tail))
      done(result.with(tail_chars: tail), refused + result.refused.map { |item| { ref: item.id, why: item.why } }, false, place)
    end

    # +ops+ as an LLMContextBatch::Request.
    def request(ops, note)
      raise ArgumentError, "ops: a list of {op:, refs:}" unless ops.is_a?(Array) && !ops.empty?

      built = ops.map do |raw|
        raise ArgumentError, "each op a Hash" unless raw.is_a?(Hash)

        raw = raw.transform_keys(&:to_sym)
        kind = raw[:op].to_s.to_sym
        raise ArgumentError, "op: one of #{OPS.join(", ")} (a restore is ctx.conversation.restore)" unless OPS.include?(kind)

        refs = raw.key?(:refs) ? Array(raw[:refs]) : [raw[:ref]].compact
        raise ArgumentError, "refs: a list of refs" if refs.empty? || !refs.all? { |ref| ref.is_a?(String) && !ref.empty? }
        raise ArgumentError, "a replace's text: a String" if kind == :replace && !raw[:text].is_a?(String)

        LLMContextBatch::Op.new(kind: kind, refs: refs, text: kind == :replace ? raw[:text] : nil)
      end
      raise ArgumentError, "note: a note for a replace" if built.any? { |op| op.kind == :replace } && note.to_s.strip.empty?

      LLMContextBatch::Request.new(ops: built, note: note.to_s)
    end

    # The asks before a save (design 6): the edit of an entry that is not
    # the model's, then the big wipe. Nil when nothing asks or every ask
    # was allowed, else the refusal's words.
    def asked(place, request, trial, asks, actor)
      conversation = place.conversation
      facts = lambda do
        LLMContextBatch::Guard::PluginAsk.new(
          who: LLMContextEdit.who(actor), what: what(conversation, trial), turns: turns_words(conversation, trial.places),
          note: request.note, freed_chars: trial.freed_chars, tail_chars: trial.tail_chars, between_turns: !place.turn?
        )
      end
      guard = place.guard
      unless asks.empty?
        answer = guard ? guard.plugin_ask(LLMContextBatch::Guard::EDIT_RULE, facts.call, place.turn_context) : nobody
        return logged_no(place, actor, answer, LLMContextBatch::Guard::EDIT_RULE) if answer
      end
      return nil unless wipe?(place, trial.places)

      answer = guard ? guard.plugin_ask(LLMContextBatch::Guard::RULE, facts.call, place.turn_context) : nobody
      answer ? logged_no(place, actor, answer, LLMContextBatch::Guard::RULE) : nil
    end

    # Whether the turn's plugin edits, the new +places+ with them, would
    # stop sending more than half of what the conversation would send now
    # without them. Weighed afresh each time: what the agent forgot in
    # between is in neither, so it hides no wipe and makes none; nor is a
    # forget still staged (llm_context.apply), which is left out soon.
    def wipe?(place, places)
      view = LLMContextView.new(strategy: place.layers)
      with = place.conversation.dup
      places.each { |index, edit| with[index] = LLMContextEdit.store(with[index].dup, edit) }
      sent, left = [without_batches(place.conversation, place.tally.batches), with].map do |conversation|
        LLMContextView.chars(view.messages(forgets_applied(conversation)))
      end
      LLMContextBatch::Guard.wipe?(sent: sent, stopped: sent - left)
    end

    # +conversation+ with its staged forgets as applied, on copies of the
    # entries that hold them.
    def forgets_applied(conversation)
      conversation.map do |entry|
        staged = LLMContextEdit.on(entry).values.select { |edit| edit.kind == :forget && !edit.applied? }
        next entry if staged.empty?

        staged.each_with_object(entry.dup) do |edit, copy|
          LLMContextEdit.store(copy, edit.with(applied_at: edit.staged_at))
        end
      end
    end

    # +conversation+ without the edits of +batches+, on copies of the
    # entries that hold them; an edit one of them replaced (a forget, a
    # stale stub) is back in its place.
    def without_batches(conversation, batches)
      counted = ->(edit) { edit&.batch && batches.include?(edit.batch) }
      conversation.map do |entry|
        own = LLMContextEdit.on(entry).values.select(&counted)
        next entry if own.empty?

        own.each_with_object(entry.dup) do |edit, copy|
          under = edit
          under = LLMContextEdit.from_h(edit.id, under.was) while counted.call(under)
          under ? LLMContextEdit.store(copy, under) : LLMContextEdit.remove(copy, edit.id)
        end
      end
    end

    # "turn 4", "turns 1–6": the turns the built edits reach.
    def turns_words(conversation, places)
      numbers = LLMContextListing.turn_numbers(conversation)
      reached = places.map { |index, _| numbers[index] }.uniq.minmax
      reached.first == reached.last ? "turn #{reached.first}" : "turns #{reached.first}–#{reached.last}"
    end

    def nobody = LLMContextBatch::Refused.text(:plugin_not_here, where: "nobody can be asked here")

    def logged_no(place, actor, answer, rule)
      Log.info(:model, "llm_context_edit", via: VIA, by: actor, why: rule, sent: false, turn_id: place.turn_id)
      answer
    end

    # Runs +request+ for real: in a turn on its own copy (with its ✂ row),
    # else on a copy of the stored list (the entries at +indexes+ copied
    # first, the rest shared, so the answer's display keeps its target),
    # put in place by the Place's commit.
    # @return [Array(LLMContextBatch::Result, Array<Hash>)] and the list it ran on
    def save(place, request, actor, now, weigh, indexes)
      if place.turn?
        conversation = place.conversation
        return [LLMContextBatch.call(conversation, request, actor: actor, now: now, weigh: weigh, emit: place.emit), conversation]
      end

      copy = place.conversation.dup
      indexes.uniq.each { |index| copy[index] = copy[index].dup }
      result = LLMContextBatch.call(copy, request, actor: actor, now: now, weigh: weigh)
      place.commit&.call(copy) if result.stored? || result.restored?
      [result, copy]
    end

    # A change on the stored messages, now in place: its ✂ row (the
    # Place's +notice+; in a turn the batch's +emit+ drew it).
    def noticed(place, after, result)
      return if place.turn? || !place.notice || !(result.stored? || result.restored?)

      place.notice.call(after, result)
    end

    # "1 step and 2 outputs": what the trial's edits cover, in the list's nouns.
    def what(conversation, result)
      calls = LLMContextStale.paired_runs(conversation).to_h { |run| [run.ref.id, run.call] }
      items = LLMContextNotice.groups(conversation, result.places, calls, Dir.pwd).flat_map { |group| group[:items] }
      counts = LLMContextBatch::List::NOUNS.to_h { |kind, noun| [noun, items.count { |item| item[:kind] == kind }] }
      LLMContextBatch::List.what(counts, joined: true)
    end

    def log(event, place, actor, result, refs:, tail:, freed: nil)
      fields = { via: VIA, by: actor, batch: result.batch_id, refs: refs.join(","), where: place.where.to_s,
                 tail_tokens: LLMContextBatch::List.tokens(tail), turn_id: place.turn_id,
                 **AnsweredModel.of(asked: place.model, configured: place.model).to_fields }
      fields[:freed_tokens] = LLMContextBatch::List.tokens(freed) if freed
      fields[:sent] = true if freed
      Log.info(:model, event, **fields.compact)
    end

    def done(result, refused, dry_run, place)
      freed = result&.freed_chars.to_i
      tail = result&.tail_chars.to_i
      stored = result ? result.stored : []
      restored = result ? result.restored : []
      cost = (LLMContextBatch::Guard.cost_sentence(freed, tail, between_turns: !place.turn?) unless stored.empty? && restored.empty?)
      Done.new(batch: dry_run || (stored.empty? && restored.empty?) ? nil : result.batch_id, stored: stored.freeze,
               restored: restored.freeze, refused: refused.map(&:freeze).freeze,
               freed_tokens: LLMContextBatch::List.tokens(freed), tail_tokens: LLMContextBatch::List.tokens(tail),
               dry_run: dry_run, cost: cost)
    end

    def sizes_of(entry) = LLMContextView.chars([entry])

    private_class_method :request, :asked, :wipe?, :without_batches, :forgets_applied, :turns_words, :nobody, :logged_no,
                         :save, :noticed, :what, :log, :done, :sizes_of
  end
end
