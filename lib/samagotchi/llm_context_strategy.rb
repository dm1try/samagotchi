# frozen_string_literal: true

require_relative "config"

module Samagotchi
  # Which LLM context strategy a turn runs under (LLMContextView): none,
  # the default, or a list of layers (stale, forget). Set by
  # llm_context.strategy, and per model or host by the flat key
  # llm_context_strategy (models.<key>, hosts.<name>), each a layer name,
  # "|"-separated names or a YAML list.
  #
  # Resolution, first set wins: the session's own (Session#llm_context,
  # set by chi --llm-context, /llm-context and the web), models.<key> (by the model's lookup
  # names, as window_tokens), hosts.<name>, then llm_context.strategy.
  # An unknown layer warns and is none (every layer is built: stale, and
  # forget, experimental, with its tool forget_outputs).
  #
  # When a layer's edits reach the prompt (LLMContextApply) is set by
  # llm_context.apply, and per model or host by the flat key
  # llm_context_apply: payoff (the default), next_request, turn_end or
  # hard_edge (nothing at turn end; at a request only at/over 95% of the
  # window, of a smaller budget when the batch is worth its re-read, or
  # with a model forget), resolved as the
  # strategy is (the session's own, the model's, the host's, then
  # llm_context.apply), each layer on its own: a model may set the strategy
  # and its host the apply rule. An unknown value warns and is payoff.
  # llm_context.protect_steps (3) and llm_context.stale_edits
  # (false: edit-driven stale stubs are opt-in, experimental) are global only.
  #
  # A soft context budget, llm_context.budget_tokens, and per model or host
  # the flat key llm_context_budget_tokens (tokens or k, 4k to 10M, or off),
  # resolved as the apply rule is, each on its own: off (nil) by default.
  # When set, ContextStatus counts its bands against it instead of the
  # window (the smaller of the two), so the forget layer's offers come
  # under it.
  #
  # Whether chi shortens old tool outputs by itself (LLMContextCut),
  # llm_context.cut, and per model or host the flat key llm_context_cut,
  # resolved as the apply rule is: window (the default: only when the next
  # request wouldn't fit the model's window, or was refused as too long),
  # budget (at the context budget too) or off (never). An unknown value
  # warns and is window.
  module LLMContextStrategy
    SETTING = "llm_context.strategy"
    KEY = "llm_context_strategy"
    NONE = :none
    LAYERS = %i[stale forget].freeze
    # The layers a turn can run under so far.
    BUILT = %i[stale forget].freeze
    # The sentence forget_outputs' description carries (global only; its
    # default is Config::DEFAULT_LLM_CONTEXT_POLICY).
    POLICY_SETTING = "llm_context.policy"

    APPLY_SETTING = "llm_context.apply"
    APPLY_KEY = "llm_context_apply"
    APPLIES = %i[payoff next_request turn_end hard_edge].freeze
    DEFAULT_APPLY = :payoff
    PROTECT_SETTING = "llm_context.protect_steps"
    DEFAULT_PROTECT_STEPS = 3
    STALE_EDITS_SETTING = "llm_context.stale_edits"
    BUDGET_SETTING = "llm_context.budget_tokens"
    BUDGET_KEY = "llm_context_budget_tokens"
    CUT_SETTING = "llm_context.cut"
    CUT_KEY = "llm_context_cut"
    CUTS = %i[window budget off].freeze
    DEFAULT_CUT = :window

    # A turn's strategy: the layers as configured, the strategy the view
    # gets (NONE, or the layers), and where it was set (:session,
    # :model_setting, :host_setting, :config); the apply rule
    # (LLMContextApply), the steps whose edited files' reads are kept
    # (protect_steps), whether an edit or write makes a read stale
    # (stale_edits; off: later reads only), the context budget in
    # tokens (budget_tokens; nil: off), and when chi cuts by itself (cut).
    Resolved = Data.define(:layers, :strategy, :source, :apply, :protect_steps, :stale_edits, :budget_tokens, :cut) do
      def initialize(apply: DEFAULT_APPLY, protect_steps: DEFAULT_PROTECT_STEPS, stale_edits: false, budget_tokens: nil,
                     cut: DEFAULT_CUT, **fields) = super

      def forget? = active_layers.include?(:forget)

      # The layers the turn runs under: none of them under none (an
      # unbuilt or unknown layer's strategy too).
      def active_layers = strategy == NONE ? [] : Array(strategy)
    end

    module_function

    # +raw+ as written (a String, "|"-separated, or a YAML list) as layers;
    # [] for none, nil for unset. An unknown name warns, naming +where+,
    # and is none.
    # @return [Array<Symbol>, nil]
    def parse(raw, where)
      return nil if raw.nil?

      names = (raw.is_a?(Array) ? raw : raw.to_s.split("|")).map { |name| name.to_s.strip.downcase }.reject(&:empty?)
      return [] if names.empty? || names == [NONE.to_s]

      unknown = names - LAYERS.map(&:to_s)
      unless unknown.empty?
        warn_once "Warning: #{where}: unknown llm_context strategy #{unknown.join(", ")} (none, or a list of " \
                  "#{LAYERS.join(", ")}); using none"
        return []
      end
      names.uniq.map(&:to_sym)
    end

    # +raw+ as written, an apply rule; nil for unset. An unknown one warns,
    # naming +where+, and is payoff.
    # @return [Symbol, nil]
    def parse_apply(raw, where)
      return nil if raw.nil? || raw.to_s.strip.empty?

      rule = raw.to_s.strip.downcase.to_sym
      return rule if APPLIES.include?(rule)

      warn_once "Warning: #{where}: unknown llm_context apply #{raw} (#{APPLIES.join(", ")}); using #{DEFAULT_APPLY}"
      DEFAULT_APPLY
    end

    # +raw+ as written, when chi cuts; nil for unset. YAML reads a bare off
    # as false, which is off. An unknown one warns, naming +where+, and is
    # window.
    # @return [Symbol, nil]
    def parse_cut(raw, where)
      word = raw.to_s.strip.downcase
      return nil if word.empty?
      return :off if word == "false"
      return word.to_sym if CUTS.include?(word.to_sym)

      warn_once "Warning: #{where}: unknown llm_context cut #{raw} (#{CUTS.join(", ")}); using #{DEFAULT_CUT}"
      DEFAULT_CUT
    end

    # +raw+ as written in config (llm_context.budget_tokens, a models: or
    # hosts: entry's llm_context_budget_tokens), read as /llm-context
    # budget reads it (.budget_tokens); nil for unset, 0 or off. Anything
    # else warns, naming +where+, and is unset.
    # @return [Integer, nil]
    def parse_budget(raw, where)
      return nil if raw.nil? || raw.to_s.strip.empty?

      tokens = budget_tokens(raw)
      tokens.zero? ? nil : tokens
    rescue ArgumentError => e
      warn_once "Warning: #{where}: #{e.message}; ignored"
      nil
    end

    # The smallest and largest budget a session or the config may set.
    MIN_BUDGET = 4_000
    MAX_BUDGET = 10_000_000
    BUDGET_OFF_WORDS = %w[off 0].freeze

    # A budget in tokens: an Integer, "64000", "64_000", "64k", or "off"
    # (0); the one grammar for /llm-context budget, chi
    # --llm-context-budget and the config.
    # @return [Integer] 0 for off
    # @raise [ArgumentError] not a budget, or one out of MIN_BUDGET..MAX_BUDGET
    def budget_tokens(raw)
      return check_budget(raw) if raw.is_a?(Integer)

      text = raw.to_s.strip
      return 0 if BUDGET_OFF_WORDS.include?(text.downcase)

      match = /\A(\d[\d_]*)(k)?\z/i.match(text)
      raise ArgumentError, "a budget is a number of tokens (64000 or 64k) or off" unless match

      check_budget(match[1].delete("_").to_i * (match[2] ? 1000 : 1))
    end

    # +tokens+, when 0 (off) or between MIN_BUDGET and MAX_BUDGET.
    # @return [Integer]
    # @raise [ArgumentError]
    def check_budget(tokens)
      return tokens if tokens.zero? || tokens.between?(MIN_BUDGET, MAX_BUDGET)

      raise ArgumentError, "a budget of #{tokens} tokens is out of range: #{MIN_BUDGET} (4k) to #{MAX_BUDGET} (10000k), or off"
    end

    # Where one value came from: :session, :model_setting, :host_setting
    # or :config, and the place, named as the other settings name theirs
    # ("session", "models: deepseek", "hosts.box", "llm_context.apply").
    Origin = Data.define(:source, :where)
    SESSION_ORIGIN = Origin.new(source: :session, where: "session")

    # What a turn's strategy, apply rule, budget and cut are, each with its
    # Origin (/llm-context, /stats, the web's info bar).
    Explained = Data.define(:resolved, :strategy, :apply, :budget_tokens, :cut) do
      # The plain form /stats, the snapshot and the web read: each value
      # with its source and place, and +own+, the session's own values
      # (LLMContextOverride#to_file; nil without any).
      # @return [Hash] symbol keys
      def summary(own = nil)
        layers = resolved.active_layers
        { strategy: layers.empty? ? NONE.to_s : layers.join(","), strategy_source: strategy.source.to_s,
          strategy_where: strategy.where, apply: resolved.apply.to_s, apply_source: apply.source.to_s,
          apply_where: apply.where, budget_tokens: resolved.budget_tokens, budget_source: budget_tokens.source.to_s,
          budget_where: budget_tokens.where, cut: resolved.cut.to_s, own: own&.to_file }
      end
    end

    # The strategy for +lookup+'s model's turn.
    # @param lookup [ModelLookup] the model's layers (EffectiveModel#lookup)
    # @param session [Array<Symbol>, nil] the session's own layers ([]: none)
    # @param session_apply [Symbol, nil] the session's own apply rule
    # @param session_budget [Integer, nil] the session's own budget (0: off)
    # @param session_cut [Symbol, nil] the session's own cut
    # @return [Resolved]
    def resolve(lookup, **) = explain(lookup, **).resolved

    # #resolve, with where each value came from.
    # @return [Explained]
    def explain(lookup, session: nil, session_apply: nil, session_budget: nil, session_cut: nil)
      layers, source, where = layers_for(lookup, session)
      apply, apply_origin = apply_for(lookup, session_apply)
      budget, budget_origin = budget_for(lookup, session_budget)
      cut, cut_origin = cut_for(lookup, session_cut)
      resolved = resolved(layers, source, where).with(apply: apply, protect_steps: protect_steps,
                                                      stale_edits: Config.get(STALE_EDITS_SETTING) == true,
                                                      budget_tokens: budget, cut: cut)
      Explained.new(resolved: resolved, strategy: Origin.new(source: source, where: where), apply: apply_origin,
                    budget_tokens: budget_origin, cut: cut_origin)
    end

    # [the budget, its Origin]: the session's own first (0 there is off,
    # whatever the model says).
    def budget_for(lookup, session_budget)
      return [session_budget.positive? ? session_budget : nil, SESSION_ORIGIN] unless session_budget.nil?

      if (setting = lookup.model(:llm_context_budget_tokens))
        return [setting.value, Origin.new(source: :model_setting, where: "models: #{setting.key}")]
      end

      budget = lookup.host(:llm_context_budget_tokens)
      return [budget, Origin.new(source: :host_setting, where: "hosts.#{lookup.host_name}")] if budget

      [parse_budget(lookup.global(BUDGET_SETTING).first, BUDGET_SETTING), Origin.new(source: :config, where: BUDGET_SETTING)]
    end

    def layers_for(lookup, session)
      return [session, :session, SESSION_ORIGIN.where] if session

      if (setting = lookup.model(:llm_context_strategy))
        return [setting.value, :model_setting, "models: #{setting.key}"]
      end

      layers = lookup.host(:llm_context_strategy)
      return [layers, :host_setting, "hosts.#{lookup.host_name}"] if layers

      [parse(lookup.global(SETTING).first, SETTING) || [], :config, SETTING]
    end

    # [the apply rule, its Origin].
    def apply_for(lookup, session_apply)
      return [session_apply, SESSION_ORIGIN] if session_apply

      if (setting = lookup.model(:llm_context_apply))
        return [setting.value, Origin.new(source: :model_setting, where: "models: #{setting.key}")]
      end

      apply = lookup.host(:llm_context_apply)
      return [apply, Origin.new(source: :host_setting, where: "hosts.#{lookup.host_name}")] if apply

      [parse_apply(lookup.global(APPLY_SETTING).first, APPLY_SETTING) || DEFAULT_APPLY,
       Origin.new(source: :config, where: APPLY_SETTING)]
    end

    # [when chi cuts, its Origin].
    def cut_for(lookup, session_cut)
      return [session_cut, SESSION_ORIGIN] if session_cut

      if (setting = lookup.model(:llm_context_cut))
        return [setting.value, Origin.new(source: :model_setting, where: "models: #{setting.key}")]
      end

      cut = lookup.host(:llm_context_cut)
      return [cut, Origin.new(source: :host_setting, where: "hosts.#{lookup.host_name}")] if cut

      [parse_cut(lookup.global(CUT_SETTING).first, CUT_SETTING) || DEFAULT_CUT, Origin.new(source: :config, where: CUT_SETTING)]
    end

    # llm_context.protect_steps: 0 or more (a negative one is the default).
    def protect_steps
      steps = Config.get(PROTECT_SETTING)
      steps.is_a?(Integer) && !steps.negative? ? steps : DEFAULT_PROTECT_STEPS
    end

    def resolved(layers, source, where)
      unbuilt = layers - BUILT
      unless unbuilt.empty?
        warn_once "Warning: #{where}: llm_context strategy #{unbuilt.join(", ")} is not built yet; using none"
      end
      Resolved.new(layers: layers, strategy: layers.empty? || !unbuilt.empty? ? NONE : layers, source: source)
    end

    def warn_once(message) = ConfigFile.warn_once(message)

    private_class_method :resolved, :warn_once, :layers_for, :apply_for, :budget_for, :cut_for
  end
end
