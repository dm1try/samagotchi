# frozen_string_literal: true

require_relative "cache_confirm"
require_relative "llm_context_stale"
require_relative "llm_context_view"
require_relative "llm_context_refs"
require_relative "tool_activity"
require_relative "token_usage"
require_relative "llm_context_edit"

module Samagotchi
  # The ✂ row a turn gets for a batch of LLM context edits the apply rule
  # let through (LLMContextApply::Outcome#applied?): the :llm_context_edited
  # event both loops emit (LLMContextApply.apply!, its +emit+), at a
  # request (+moment+ :request; a forget_outputs call's batch too) or at the
  # end of a turn (:turn_end); never for the warm-up, a held or a staged
  # batch, or a restore (the forget_outputs row says it). The web and the
  # TUI print +text+ as it is; the web's hover lists +groups+.
  #
  # {type: :llm_context_edited, moment:, why:, freed_tokens:, tail_tokens:,
  #  staged:, text: "✂ forgot 2 outputs, stubbed 1 stale read · frees ~4.1k
  #  tokens (paid off)", groups: [{kind: "stale", items: [{id, tool, title,
  #  note}]}, {kind: "forget", note:, by:, items: [{id, tool, title, kept}]}]}
  #
  # The stale items share one group, each with its own note; a forget group
  # is one forget_outputs call's (the view's key: note, by and staged_at),
  # its note once. Tokens are chars/4, so "~".
  #
  # Edits on any entry (messages-edit P2): a drop and a replace get groups
  # of their own ({kind: "drop"|"replace", note:, by:, items:}), one per
  # batch (LLMContextBatch; an edit saved before batches by the view's
  # key), and any group may hold a whole step ({kind: "step", ref:
  # "step:t41"}), an answer ({kind: "answer", ref: "#31:9c1e"}) or another
  # entry ({kind: "message", ref:}) beside outputs; a step's results are
  # listed as the step. The words name who made each edit that isn't the
  # model's ("loop-guard dropped 1 step"). +batches+ lists the batches the
  # row applied, [{id:, kind:, by:}] (id nil for an edit saved before
  # batches). An always-on batch made in a turn (a drop, a replace: never
  # staged) gets its row too (LLMContextBatch.call's +emit+), and so does a
  # plugin's restore of one ({kind: "restore"}: "✂ loop-guard restored 1
  # step"); a plugin's batch on the stored messages (a command, after_turn)
  # gets the same row between turns (LLMContextBatch.stored_notice, through
  # Engine#announce_stored_edit).
  #
  # chi's own cut (LLMContextCut) is a {kind: "cut"} group: "✂ chi shortened
  # 109 old outputs · frees ~126.0k tokens (the context window was full)".
  module LLMContextNotice
    TYPE = :llm_context_edited
    # A forget's note on the row, at most (the stub keeps all of it).
    NOTE_MAX = 300
    # A restore's group (LLMContextBatch.notice_event: a drop or a replace
    # taken off, outside the agent's forget_outputs, whose own row says it).
    RESTORE = "restore"
    WHY = { payoff: "paid off", top_bucket: "the context is nearly full", turn_end: "at turn end",
            hard_edge: "at the hard edge", overflow: "after a context overflow",
            window: "the context window was full", budget: "the budget of %<budget>s was reached" }.freeze

    module_function

    # @param outcome [LLMContextApply::Outcome] an applied one
    # @param moment [Symbol] :request or :turn_end
    # @param budget [Integer, nil] the budget a cut's why :budget names, in tokens
    # @return [Hash] the event
    def event(conversation, outcome, moment:, cwd: Dir.pwd, budget: nil)
      calls = LLMContextStale.paired_runs(conversation).to_h { |run| [run.ref.id, run.call] }
      places = outcome.places.empty? ? outcome.applied.map { |edit| [nil, edit] } : outcome.places
      groups = groups(conversation, places, calls, cwd)
      freed = tokens(outcome.freed_chars)
      event = { type: TYPE, moment: moment.to_s, why: outcome.why.to_s, freed_tokens: freed,
                tail_tokens: tokens(outcome.tail_chars), staged: outcome.staged,
                text: text(groups, freed, WHY[outcome.why] && format(WHY[outcome.why], budget: CacheConfirm.size_text(budget)),
                           outcome.staged), groups: groups }
      batches = batches(places)
      batches.empty? ? event : event.merge(batches: batches)
    end

    # The edits' groups: the stale ones in one, then one per call (a forget,
    # a drop, a replace), in the order applied (public: the list of edits,
    # LLMContextBatch::List, names an edit's items so).
    def groups(conversation, places, calls, cwd)
      stale = places.select { |_, edit| edit.kind == :stale }
      groups = []
      unless stale.empty?
        groups << { kind: "stale", items: stale.map { |_, edit| item(edit, calls, cwd).merge(note: edit.note) } }
      end
      places.reject { |_, edit| edit.kind == :stale }.group_by { |_, edit| key(edit) }.each_value do |group|
        edit = group.first.last
        groups << { kind: edit.kind.to_s, note: cut(edit.note.to_s), by: edit.by,
                    items: group_items(conversation, group, calls, cwd) }
      end
      groups
    end

    # The edits of one call: its batch, else the view's key (public: the
    # list of edits groups by it).
    def key(edit) = edit.batch || [edit.kind, edit.note, edit.by, edit.staged_at]

    # One call's items: its outputs (as before), its steps (a step's
    # results as the step: those of a step whose model entry holds the
    # call's edit, or, when the call left steps out, a step whose every
    # result it holds — a forget's first step), its answers and messages.
    def group_items(conversation, group, calls, cwd)
      selves = group.select { |index, edit| index && edit.id == LLMContextEdit::SELF }.map(&:first)
      steps = selves.select { |index| LLMContextView.step?(conversation[index]) }
      held = group.reject { |_, edit| edit.id == LLMContextEdit::SELF }.to_set { |_, edit| edit.id }
      seen = Set.new
      items = group.filter_map do |index, edit|
        if edit.id == LLMContextEdit::SELF
          entry_item(conversation, index, seen, calls, cwd) unless steps.include?(index) && seen.include?(index)
        else
          model = index && step_of(conversation, index)
          if model && (steps.include?(model) || (!steps.empty? && step_ids(conversation, model).all? { |id| held.include?(id) }))
            entry_item(conversation, model, seen, calls, cwd)
          else
            output_item(edit, calls, cwd)
          end
        end
      end
      items.compact
    end

    def output_item(edit, calls, cwd)
      kept = edit.keep.map { |first, last| first == last ? first.to_s : "#{first}-#{last}" }
      item(edit, calls, cwd).merge(kept: kept.empty? ? nil : kept.join(", ")).compact
    end

    # A whole entry's item (once per entry): a step (its ref, its first
    # call's tool and row title, as an output's item names them, and +ids+:
    # every result's output id, which the page finds the step's rows by),
    # an answer or a message.
    def entry_item(conversation, index, seen, calls, cwd)
      return nil unless seen.add?(index)

      entry = conversation[index]
      if LLMContextView.step?(entry)
        ref = LLMContextRefs.step_ref(conversation, index)
        named = ref ? named(ref.delete_prefix(LLMContextRefs::STEP_PREFIX), calls, cwd).except(:id) : {}
        ids = step_ids(conversation, index)
        { kind: "step", ref: ref, **named, ids: ids.empty? ? nil : ids }.compact
      else
        { kind: entry[:role].to_s == "model" ? "answer" : "message", ref: LLMContextRefs.entry_ref(conversation, index) }
      end
    end

    # The index of the model entry whose step holds the result at +index+.
    def step_of(conversation, index)
      return nil unless conversation[index] && conversation[index][:role].to_s == "tool_response"

      model = index - 1
      model -= 1 while model.positive? && conversation[model][:role].to_s == "tool_response"
      model >= 0 && LLMContextView.step?(conversation[model]) ? model : nil
    end

    def step_ids(conversation, model)
      LLMContextView.step_results(conversation, model).flat_map { |at| ToolIds.refs_at(conversation, at).map(&:id) }
    end

    # [{id:, kind:, by:}] per call, in order (stale stubs have none, nor
    # a restore: the batch it took back is gone, so the row's tap opens
    # the list at no edit).
    def batches(places)
      places.reject { |_, edit| %i[stale restore].include?(edit.kind) }.map(&:last).uniq { |edit| key(edit) }
            .map { |edit| { id: edit.batch, kind: edit.kind.to_s, by: edit.by } }
    end

    # An output's id, its tool and its row's title (ToolActivity.tool_title;
    # none when its call can't be told).
    def item(edit, calls, cwd) = named(edit.id, calls, cwd)

    def named(id, calls, cwd)
      call = calls[id]
      return { id: id } unless call

      name = call[:name].to_s
      { id: id, tool: name, title: ToolActivity.tool_title(name, call, cwd: cwd) }.compact
    end

    # "✂ forgot 2 outputs, loop-guard dropped 1 step, stubbed 1 stale
    # read · frees ~4.1k tokens (paid off) · 1 more staged".
    def text(groups, freed, why, staged)
      done = []
      forgot = counted(groups.select { |group| group[:kind] == "forget" })
      done << "forgot #{forgot}" unless forgot.empty?
      { "drop" => "dropped", "replace" => "edited", "restore" => "restored" }.each do |kind, verb|
        groups.select { |group| group[:kind] == kind }.group_by { |group| group[:by] }.each do |by, made|
          done << "#{LLMContextEdit.who(by)} #{verb} #{counted(made)}"
        end
      end
      stale = groups.select { |group| group[:kind] == "stale" }.sum { |group| group[:items].size }
      done << "stubbed #{count(stale, "stale read")}" if stale.positive?
      cut = groups.select { |group| group[:kind] == "cut" }.sum { |group| group[:items].size }
      done << "chi shortened #{count(cut, "old output")}" if cut.positive?
      # A restore frees nothing: its row says what it took back (and its
      # caller the cost, LLMContextBatch.stored_notice).
      return "✂ #{done.join(", ")}" if groups.all? { |group| group[:kind] == RESTORE }

      frees = freed.positive? ? "frees ~#{k(freed)}" : "frees nothing"
      frees += " (#{why})" if why
      line = "✂ #{done.join(", ")} · #{frees}"
      staged.positive? ? "#{line} · #{staged} more staged" : line
    end

    NOUNS = { nil => "output", "step" => "step", "answer" => "answer", "message" => "message" }.freeze

    # "2 outputs, 1 step": the groups' items by kind, in NOUNS' order.
    def counted(groups)
      items = groups.flat_map { |group| group[:items] }
      NOUNS.filter_map do |kind, noun|
        number = items.count { |item| item[:kind] == kind }
        count(number, noun) if number.positive?
      end.join(", ")
    end

    def count(number, noun) = "#{number} #{noun}#{"s" unless number == 1}"

    def tokens(chars) = [(chars / TokenUsage::CHARS_PER_TOKEN).ceil, 0].max

    # "4.1k tokens", "640 tokens".
    def k(tokens) = tokens >= 1000 ? format("%.1fk tokens", tokens / 1000.0) : "#{tokens} tokens"

    def cut(note) = note.length > NOTE_MAX ? "#{note[0, NOTE_MAX - 1]}…" : note

    private_class_method :group_items, :output_item, :entry_item, :step_of, :step_ids, :batches, :item, :named,
                         :text, :counted, :count, :tokens, :k, :cut
  end
end
