# frozen_string_literal: true

require "time"
require_relative "llm_context_edit"
require_relative "llm_context_stale"
require_relative "llm_context_view"
require_relative "log"
require_relative "token_usage"

module Samagotchi
  # The ✂ row's builder (#apply!), loaded on first use: the test kit loads
  # this file (through the strategy) and never emits a row.
  autoload :LLMContextNotice, File.expand_path("llm_context_notice", __dir__)

  # When a layer's edits reach the prompt: the apply rule
  # (llm_context.apply, LLMContextStrategy). Every edit breaks the prompt
  # cache from the earliest entry it changes, so the edits due at one point
  # go in one batch, under one cache break.
  #
  # Two points ask (#run!): each request of both loops (+moment+ :request,
  # the warm-up too, as the next turn's first request) and the end of a
  # turn the model answered (+moment+ :turn_end). What waits between them is
  # staged: for the stale layer it is worked out again at each point from
  # the conversation itself (LLMContextStale.found with changes), so
  # nothing is kept for it and a --resume stages the same; an edit saved
  # with no applied_at (a later layer's, forget) is staged too. Only an
  # applied edit is saved (LLMContextEdit.store), and it stays.
  #
  # The rules, at a request:
  # - next_request: a read a later read superseded is applied at once (P2's
  #   behaviour); one only an edit or write superseded waits for turn end.
  # - turn_end: nothing; all of it at turn end. Where a warm-up follows
  #   (the native loop on a local llama.cpp) it warms the edited prompt;
  #   elsewhere the break moves to the next turn's first request.
  # - payoff: the whole batch is applied when the tokens it frees are at
  #   least the tail it makes the server read again (from the earliest
  #   edited entry to the end, as sent after it); otherwise it waits for
  #   turn end. In the top ContextStatus bucket the rule tightens: a stale
  #   batch applies only when it frees at least a tenth of that tail (a
  #   tiny trim is not worth a full re-read), a model forget (by: model)
  #   always applies, and at/over 95% of what the buckets count against
  #   (hard edge) everything applies. Below the top bucket payoff is as
  #   above.
  # - hard_edge: nothing at turn end; at a request, everything at once
  #   only when the prompt about to be sent is at/over HARD_EDGE_PCT (95%)
  #   of what the buckets count against (the prompt's own estimate,
  #   ContextStatus#estimated_pct_for, before the request's observe, so a
  #   turn's first request counts too), or when a model forget (by: model)
  #   takes the whole staged queue with it; below the edge it holds. With
  #   context.status off there is no estimate: it acts as payoff, and says
  #   so once.
  # After a turn failed on a context overflow, the next request applies
  # everything staged, under every rule (#apply!'s +overflow+).
  # At turn end every staged edit is applied, under each rule but hard_edge.
  #
  # Never applied, at any point: a stale stub of a read of a file the
  # last +protect_steps+ steps edited (LLMContextStale.protected_ids); a
  # forget was checked against them when the model made it.
  module LLMContextApply
    RULES = %i[payoff next_request turn_end hard_edge].freeze
    MOMENTS = %i[request turn_end].freeze

    # In the top ContextStatus bucket, a stale-stub batch applies only when it
    # frees at least this fraction of the tail it makes the server read again
    # (freed/tail, both chars); below it the batch is held (staged, grows, and
    # turn end applies everything as today). A forget the model asked for
    # (by: model) is never held: the model chose to pay now.
    TOP_BUCKET_MIN_FREED_RATIO = 0.1
    # At/over this estimated percentage of what the buckets count against
    # (min of budget and window, as ContextStatus counts it), a batch applies
    # anyway in the top bucket under payoff, and is the only request-time
    # trigger under the hard_edge rule (the context is nearly full).
    HARD_EDGE_PCT = 95.0

    # One staged edit: the entry it goes on, the edit (applied_at nil) and
    # whether only a change superseded its read (never sent mid-edit).
    Staged = Data.define(:index, :edit, :change) do
      def change? = change
    end

    # What a point did: the edits it applied (saved on the entries), how
    # many stay staged, and for the batch it weighed (the applied one, or
    # under payoff the one it held back) the chars it frees and the tail
    # it makes the server read again; +why+: :next_request, :turn_end,
    # :payoff, :top_bucket, :hard_edge or :overflow when it applied, :held
    # when payoff or hard_edge held a batch back, nil when there was
    # nothing to weigh.
    # +places+: the applied edits as [entry index, LLMContextEdit] pairs,
    # so the ✂ row can name a whole entry's edit (LLMContextNotice).
    # +at+: the first changed request entry index (measure computes it),
    # so a drop can be matched to the trim that caused it in the log.
    Outcome = Data.define(:applied, :staged, :freed_chars, :tail_chars, :why, :places, :at) do
      def initialize(places: [], at: nil, **fields) = super

      def self.none = new(applied: [], staged: 0, freed_chars: 0, tail_chars: 0, why: nil, at: nil)

      def applied? = !applied.empty?
    end

    module_function

    # Before each request of both loops (+moment+ :request; the warm-up
    # too, on its own copy, as the next turn's first request) and at the
    # end of a turn the model answered (:turn_end): +llm_context+'s layers
    # (LLMContextStrategy::Resolved, the turn's) stage their edits on
    # +conversation+ and its apply rule (#run!) saves the batch it lets
    # through as applied, so the request about to be sent (or the next
    # turn's first, and the warm-up) is the first with the stubs.
    # +context+: the turn's ContextStatus (payoff applies in its top bucket;
    # an applied batch rebases its estimate, ContextStatus#edited!). none
    # changes nothing. Logged as llm_context_apply when a batch is applied
    # (+model+: the run's model name, in the line), and shown to the user as
    # a ✂ row (+emit+ takes the :llm_context_edited event, LLMContextNotice;
    # the warm-up's own copy, +warmup+, has neither). A batch the payoff
    # or hard_edge rule holds back is logged once when the hold starts
    # (why: :held, with freed and tail), not on every request; the flag
    # lives on the ContextStatus (held_logged? / mark_held_logged!), cleared
    # by an apply (edited!), so each session's context tracks its own hold.
    # With no context, a held batch is not logged.
    # +prompt_chars+ / +window+ / +image_tokens+: the prompt about to be
    # sent, for the hard_edge rule's own estimate before the request's
    # observe (ContextStatus#estimated_pct_for); without them it falls back
    # to the status line's value. +overflow+: the previous turn failed on a
    # context overflow, so this request applies everything staged, under
    # every rule.
    # @return [Outcome]
    def apply!(conversation, llm_context, moment: :request, context: nil, warmup: false, emit: nil, model: nil,
               prompt_chars: nil, window: nil, image_tokens: 0, overflow: false)
      view = LLMContextView.for(llm_context)
      return Outcome.none if view.none?

      rule = effective_rule(llm_context.apply)
      hard_edge = hard_edge?(rule, context, prompt_chars, window, image_tokens)
      outcome = run!(conversation, layers: view.layers, rule: rule, moment: moment,
                                   protect_steps: llm_context.protect_steps, top_bucket: context&.top_bucket? || false,
                                   hard_edge: hard_edge, changes: llm_context.stale_edits, overflow: overflow)
      if outcome.applied?
        # The prompt just shrank: the context estimate counts from it.
        # ContextStatus#edited! also clears the held-log flag: an apply
        # ends any hold, so the next hold logs again.
        context&.edited!
        unless warmup
          log_applied(outcome, rule, moment, model)
          emit_applied(emit, conversation, outcome, moment) if emit
        end
      elsif outcome.why == :held && !warmup && context && !context.held_logged?
        # The hold just started: log it once, on this context.
        context.mark_held_logged!
        log_held(outcome, rule, moment, model)
      end
      outcome
    end

    # hard_edge needs an estimate; with context.status off there is none,
    # so it acts as payoff, and says so once (as unknown settings do).
    # Decided on the class-level setting (ContextStatus.enabled?'s own read,
    # not a ContextStatus instance): a turn end or the warm-up passes no
    # context, and they act as payoff too.
    def effective_rule(rule)
      return rule unless rule == :hard_edge && Config.get("context.status") == false

      warn_hard_edge_status_off
      :payoff
    end

    def warn_hard_edge_status_off
      return if @hard_edge_status_warned

      @hard_edge_status_warned = true
      Log.warn(:config, "config_warning",
               echo: "Warning: llm_context apply hard_edge needs context.status on (its 95% check); using payoff")
    end

    # At/over HARD_EDGE_PCT: under hard_edge, the prompt about to be sent's
    # own estimate when the loop gave it, else the status line's value;
    # under the other rules, the status line's value (payoff's top-bucket
    # check, as before).
    def hard_edge?(rule, context, prompt_chars, window, image_tokens)
      if rule == :hard_edge && prompt_chars && window && context
        pct = context.estimated_pct_for(prompt_chars, window: window, image_tokens: image_tokens)
        return pct && pct >= HARD_EDGE_PCT if pct
      end

      display = context&.display
      !!(display && display[:est_pct].to_f >= HARD_EDGE_PCT)
    end

    def log_applied(outcome, rule, moment, model)
      Log.info(:model, "llm_context_apply", rule: rule, at: moment, why: outcome.why,
                                            applied: outcome.applied.size, ids: outcome.applied.map(&:id).join(","),
                                            staged: outcome.staged, freed: (outcome.freed_chars / TokenUsage::CHARS_PER_TOKEN).ceil,
                                            tail: (outcome.tail_chars / TokenUsage::CHARS_PER_TOKEN).ceil,
                                            model: model, entry: outcome.at)
    end

    def log_held(outcome, rule, moment, model)
      Log.info(:model, "llm_context_apply", rule: rule, at: moment, why: :held,
                                            applied: 0, ids: "", staged: outcome.staged,
                                            freed: (outcome.freed_chars / TokenUsage::CHARS_PER_TOKEN).ceil,
                                            tail: (outcome.tail_chars / TokenUsage::CHARS_PER_TOKEN).ceil,
                                            model: model, entry: outcome.at)
    end

    # The batch's ✂ row; a row that can't be built never breaks the turn.
    def emit_applied(emit, conversation, outcome, moment)
      emit.call(LLMContextNotice.event(conversation, outcome, moment: moment))
    rescue StandardError => e
      Log.warn(:model, "llm_context_notice_failed", error: e.class.name, message: e.message)
    end

    # Stages what +layers+ find on +conversation+ and applies what +rule+
    # lets through at +moment+.
    # @param top_bucket [Boolean] the context is in the top ContextStatus bucket
    # @param hard_edge [Boolean] the context is at/over 95% of what the buckets count against
    # @param overflow [Boolean] the previous turn failed on a context
    #   overflow, so this request applies everything staged, under every rule
    # @param changes [Boolean] an edit or write makes a read stale too
    #   (llm_context.stale_edits; off: later reads only, P2's rule)
    # @return [Outcome]
    def run!(conversation, layers:, rule:, moment:, protect_steps:, top_bucket: false, hard_edge: false, root: Dir.pwd,
             now: Time.now.utc.iso8601(3), changes: false, overflow: false)
      layers = Array(layers)
      return Outcome.none if layers.empty?

      staged = stage(conversation, layers, protect_steps, root, now, changes)
      return Outcome.none if staged.empty?

      batch, why, measured = choose(conversation, layers, staged, rule, moment, top_bucket, hard_edge, overflow: overflow)
      freed, tail, at = measured || measure(conversation, layers, batch, now)
      places = batch.map do |item|
        edit = item.edit.with(applied_at: now)
        LLMContextEdit.store(conversation[item.index], edit)
        [item.index, edit]
      end
      Outcome.new(applied: places.map(&:last), staged: staged.size - batch.size, freed_chars: freed, tail_chars: tail,
                  why: why, places: places, at: at)
    end

    # The edits waiting to reach the prompt.
    # @return [Array<Staged>]
    def stage(conversation, layers, protect_steps, root, now, changes)
      staged = []
      kept = LLMContextStale.protected_ids(conversation, steps: protect_steps, root: root)
      if layers.include?(:stale)
        LLMContextStale.found(conversation, root: root, changes: changes).each do |stale|
          edit = LLMContextEdit.new(id: stale.run.ref.id, kind: :stale, note: stale.note, by: LLMContextStale::BY,
                                    staged_at: now, applied_at: nil)
          staged << Staged.new(index: stale.run.index, edit: edit, change: stale.change?)
        end
      end
      # A forget passed its own check when the model made it
      # (LLMContextForget: a read the model edits against goes only with
      # lines kept); the rule holds back only stale's.
      staged.concat(saved_staged(conversation, layers))
            .reject { |item| item.edit.kind == :stale && kept.include?(item.edit.id) }
    end

    # [the batch to apply, why, its [freed, tail, at] when payoff or
    # hard_edge measured it] at +moment+ under +rule+.
    def choose(conversation, layers, staged, rule, moment, top_bucket, hard_edge, overflow: false)
      # A context overflow failed the last turn: this request applies
      # everything staged, under every rule, so nothing stays stuck.
      return [staged, :overflow] if moment == :request && overflow

      if moment == :turn_end
        # hard_edge never applies at turn end: the batch waits for a
        # request at/over the edge (or a model forget).
        return [[], :held, measure(conversation, layers, staged)] if rule == :hard_edge

        return [staged, :turn_end]
      end

      case rule
      when :hard_edge
        # At the edge, everything at once; a model forget (LLMContextForget::BY)
        # takes the whole staged queue with it; below the edge, hold.
        return [staged, :hard_edge] if hard_edge
        return [staged, :hard_edge] if staged.any? { |item| item.edit.kind == :forget && item.edit.by == "model" }

        [[], :held, measure(conversation, layers, staged)]
      when :next_request
        batch = staged.reject(&:change?)
        [batch, batch.empty? ? nil : :next_request]
      when :payoff
        if top_bucket
          # In the top bucket: apply anyway at hard edge (>= 95%), any forget
          # (kind: :forget, model or user) always, otherwise only a stale
          # batch that frees at least tail/10. A tiny stale batch is held
          # (staged, grows, turn end applies everything as today).
          return [staged, :top_bucket] if hard_edge

          measured = measure(conversation, layers, staged)
          freed, tail, = measured
          forget_batch = staged.any? { |item| item.edit.kind == :forget }
          return [staged, :top_bucket, measured] if forget_batch
          return [staged, :top_bucket, measured] if freed >= tail * TOP_BUCKET_MIN_FREED_RATIO

          return [[], :held, measured]
        end

        measured = measure(conversation, layers, staged)
        freed, tail, = measured
        freed >= tail ? [staged, :payoff, measured] : [[], :held, measured]
      else
        [[], nil]
      end
    end

    # The chars +batch+ frees from what +conversation+ sends now, and the
    # chars sent after it from the first entry it changes on (the tail the
    # server reads again): its earliest edited entry, or before it the
    # result a dropped step's note line rides on.
    # @return [Array(Integer, Integer, Integer)] [freed, tail, at] where +at+
    #   is the first changed request entry index (measure's +first+ value)
    def measure(conversation, layers, batch, now = "now")
      return [0, 0, nil] if batch.empty?

      view = LLMContextView.new(strategy: layers)
      trial = conversation.dup
      batch.each do |item|
        trial[item.index] = trial[item.index].dup if trial[item.index].equal?(conversation[item.index])
        LLMContextEdit.store(trial[item.index], item.edit.with(applied_at: now))
      end
      before = view.messages(conversation)
      after = view.messages(trial)
      first = batch.map(&:index).min
      first = (0...first).find { |at| before[at] != after[at] } || first
      [sent_chars(before) - sent_chars(after), sent_chars(after[first..]), first]
    end

    def sent_chars(entries) = LLMContextView.chars(entries)

    # What applying +edits+ ([entry index, LLMContextEdit] pairs) would
    # free under +layers+, and the tail after them, in chars (#measure).
    # @return [Array(Integer, Integer)]
    def weigh(conversation, layers:, edits:)
      measure(conversation, Array(layers), edits.map { |index, edit| Staged.new(index: index, edit: edit, change: false) })
    end

    # Edits saved unapplied on the entries, of +layers+ (forget saves its
    # edits so, LLMContextForget): an output's, and a whole entry's (a
    # step's model entry, an answer).
    def saved_staged(conversation, layers)
      conversation.each_with_index.flat_map do |entry, index|
        next [] unless entry[:edits].is_a?(Hash)

        LLMContextEdit.on(entry).values.reject(&:applied?).select { |edit| layers.include?(edit.kind) }
                      .map { |edit| Staged.new(index: index, edit: edit, change: false) }
      end
    end

    private_class_method :effective_rule, :warn_hard_edge_status_off, :hard_edge?, :stage, :choose, :measure,
                         :saved_staged, :log_applied,
                         :log_held, :emit_applied
  end
end
