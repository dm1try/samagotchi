# frozen_string_literal: true

require_relative "answered_model"
require_relative "host_registry"
require_relative "log"
require_relative "context_window"
require_relative "llm_context_strategy"
require_relative "model_lookup"
require_relative "model_profile"
require_relative "reasoning_history"
require_relative "sampling_settings"
require_relative "served_model"
require_relative "served_ref"
require_relative "steer_cut"
require_relative "steer_cut_after"
require_relative "thinking"
require_relative "vision_support"

module Samagotchi
  # The model a session runs on, as set: the name (maybe an alias;
  # HostRegistry#resolve applies it) and the name as typed at start or at
  # the last /model. One value, swapped in one assignment, so a reader on
  # another thread never pairs one model's name with another's typed name.
  ModelChoice = Data.define(:name, :typed)

  # The effective model resolved once (HostRegistry#resolve: its host and
  # client, the id sent) with the names its models: entry may be under
  # (HostRegistry#lookup_names), and its settings read from them through
  # one ModelLookup (every layer's input, with the registry's env). An
  # immutable snapshot built per read, never kept across reads: config.yml,
  # a model listing (which may move a bare id to another host) and another
  # process's saved lists all change what a resolve gives without any
  # /model. Frozen, so any thread may hold one.
  #
  # Each setting reader rescues its own failure and gives the fallback the
  # Engine has always given (Unresolved); building one raises as
  # HostRegistry#resolve does (SessionModelSettings#model_setting gives the
  # fallback then).
  EffectiveModel = Data.define(:registry, :name, :typed, :target, :names, :lookup, :resolved_ref) do
    def initialize(registry:, name:, typed:, target:, names:, lookup:, resolved_ref: nil)
      super
    end

    # @param registry [HostRegistry]
    # @param choice [ModelChoice]
    # @param models [Hash{String => ModelSettings}, nil] one models: map for
    #   many models (a picker); ModelSettings.all at each read by default
    # @param served_id [String, nil] a served ref's id as the turn pinned it
    #   (ModelBinding#served_id): it wins over the registry's lookup
    # @raise what HostRegistry#resolve raises
    def self.of(registry, choice, models: nil, served_id: nil)
      # Only with a pin: a registry stand-in (a picker's, a spec's) takes the name alone.
      target = served_id ? registry.resolve(choice.name, served_id: served_id) : registry.resolve(choice.name)
      names = registry.lookup_names(choice.typed, resolved: choice.name, target: target)
      new(registry: registry, name: choice.name, typed: choice.typed, target: target, names: names,
          lookup: ModelLookup.for(target, names: names, models: models, env: registry.env))
    end

    # Build from a ModelRef that has already applied its one alias pass. The
    # typed name remains available for labels and settings lookup, while #ref
    # stays pinned to this resolution instead of parsing the alias again.
    def self.of_resolved(registry, choice, ref, models: nil)
      target = registry.resolve(ref)
      names = registry.lookup_names(choice.typed, resolved: ref.ref, target: target, resolved_ref: ref.ref)
      new(registry: registry, name: choice.name, typed: choice.typed, target: target, names: names,
          lookup: ModelLookup.for(target, names: names, models: models, env: registry.env), resolved_ref: ref.ref)
    end

    # A saved session's model (no worker): its model name, the default when
    # blank, and the name it was typed as.
    # @param session [Session]
    def self.of_session(session, registry:)
      name = session.model_name.to_s.strip.empty? ? ModelProfile.required_model_name(nil) : session.model_name
      of(registry, ModelChoice.new(name: name, typed: session.model_typed || name))
    end

    # A saved session's LLM context strategy, apply rule and budget, each
    # with where it came from (LLMContextStrategy::Explained#summary), as
    # its worker would resolve them; nil when they can't be (an unreadable
    # config, a model that resolves nowhere). From config and the registry
    # only: no network, no model call. What a session page, a session
    # list's ctx % and a spawn-time check all read.
    # @param session [Session, nil]
    # @param registry [HostRegistry, nil] the hosts to resolve against;
    #   HostRegistry.current by default
    # @return [Hash, nil] Explained#summary, symbol keys
    def self.session_llm_context(session, registry: nil)
      return nil if session.nil?

      own = session.llm_context
      of_session(session, registry: registry || HostRegistry.current).llm_context_explained(own&.resolve_args || {})&.summary(own)
    rescue StandardError # degrade-ok: a saved session's model that resolves nowhere has no budget to show; the readers log their own
      nil
    end

    # The budget a saved session's turns run under
    # (.session_llm_context's :budget_tokens), nil when it is off or can't
    # be resolved. What a session list's ctx % counts against, so a saved
    # session's fill reads as the live meter.
    # @return [Integer, nil]
    def self.session_budget(session, registry: nil)
      session_llm_context(session, registry: registry)&.fetch(:budget_tokens, nil)
    end

    def entry = target.entry
    def client = target.client
    # The id the host is sent (HostRegistry#sent_model_id's, from this
    # resolve): what a turn's wire, settings and checks name.
    def bare = target.bare_model
    def host_name = entry.name

    # A chat host (api: openai or anthropic), whose loop uses no prompt profile.
    def chat? = entry.chat?

    # The resolved ref a session stores (ModelRef#ref): no resolve.
    def ref = resolved_ref || registry.model_ref(name).ref

    # Whether the model is a served ref (main:served: whatever its host
    # serves now; ServedRef).
    def served_ref? = resolved_ref ? ServedRef.stored?(resolved_ref) : ServedRef.served?(registry.model_ref(name))

    # The ref this model's generations are counted under (SessionMetrics'
    # per-model segments, Engine#generation_model_ref): #ref, or for a
    # served ref the host and the id it resolved to ("main:q8"; #ref while
    # nothing is known).
    def turn_ref
      id = served_id
      id ? "#{host_name}:#{id}" : ref
    end

    # A served ref's id as resolved (the turn's pin, else what its host's
    # last listing knows; no request), nil for any other model or while
    # nothing is known: the UIs' "served · <id>" (session state's
    # model_served).
    # @return [String, nil]
    def served_id = served_ref? && !ServedRef.word?(bare) ? bare : nil

    # The configured request parameters (hosts: and models: sampling).
    def sampling
      SamplingSettings.for(lookup)
    rescue StandardError => e
      unresolved(:sampling_unresolved, e, SamplingSettings::EMPTY)
    end

    # "temperature=0.6 (hosts.work)", nil when none.
    def sampling_summary
      SamplingSettings.summary(lookup)
    rescue StandardError => e
      unresolved(:sampling_unresolved, e, nil)
    end

    # The thinking level (Thinking.resolve), the session's +own+ first.
    def thinking(own:)
      Thinking.resolve(lookup, session: own).first
    rescue StandardError => e
      unresolved(:thinking_unresolved, e, Thinking::DEFAULT)
    end

    # The thinking level with where it came from (SettingExplained), nil
    # when it can't be resolved.
    def thinking_explained(own:)
      explained = Thinking.explain(lookup, session: own)
      model_levels = Thinking.model_levels(self, thinking_effort_answer)
      explained.with(model_levels: model_levels)
    rescue StandardError => e
      unresolved(:thinking_unresolved, e, nil)
    end

    # The worker's answer without asking the host: a settled turn, a fresh
    # adapter list, a recent failure, or nothing known.
    def thinking_effort_answer
      return unless %i[openai anthropic].include?(entry&.api&.to_sym)

      adapter = registry.adapter_for(entry)
      return unless %i[settled_efforts models_if_fresh list_failed?].all? { |method| adapter.respond_to?(method) }

      settled = adapter.settled_efforts(bare)
      return settled if settled

      models = adapter.models_if_fresh
      if models
        return Thinking::EffortAnswer.from_model(LLM::ModelInfo.find(models, bare))
      end

      Thinking::EffortAnswer.new(efforts: nil, why: :failed, default_effort: nil) if adapter.list_failed?
    rescue StandardError => e
      unresolved(:thinking_effort_unresolved, e, nil)
    end

    # What a thinking level change costs the prompt cache
    # (Thinking.cache_cost); the block gives the prompt profile, asked only
    # on a native host; a local chat host's is the one its name says. Raises.
    # @return [Symbol]
    def thinking_cache_cost(&)
      return Thinking.cache_cost(target, inferred: ModelProfile.inferred_profile_name(bare)) if entry&.chat?

      Thinking.cache_cost(target, profile: yield&.name)
    end

    # The reasoning_history level (ReasoningHistory.resolve), the session's
    # +own+ first.
    def reasoning_history(own:)
      ReasoningHistory.resolve(lookup, session: own).first
    rescue StandardError => e
      unresolved(:reasoning_history_unresolved, e, ReasoningHistory::DEFAULT)
    end

    # The reasoning_history level with where it came from (SettingExplained);
    # nil on a native host unless +native+ (its loop ignores the level), or
    # when it can't be resolved.
    def reasoning_history_explained(own:, native: false)
      return nil unless native || entry&.chat?

      ReasoningHistory.explain(lookup, session: own)
    rescue StandardError => e
      unresolved(:reasoning_history_unresolved, e, nil)
    end

    # "drop (models: qwen)"; nil for the default, on a native host, or when
    # it can't be resolved.
    def reasoning_history_summary(own:)
      return nil unless entry&.chat?

      level, source = ReasoningHistory.resolve(lookup, session: own)
      source ? ReasoningHistory.label(level, source) : nil
    rescue StandardError => e
      unresolved(:reasoning_history_unresolved, e, nil)
    end

    # What a reasoning_history change from +from+ to +to+ costs the prompt
    # cache, given +conversation+ (ReasoningHistory.cache_cost).
    def reasoning_history_cache_cost(from, to, conversation:)
      ReasoningHistory.cache_cost(from, to, target: target, conversation: conversation)
    rescue StandardError => e
      unresolved(:reasoning_history_unresolved, e, nil)
    end

    # [seconds, source] a cut waits for thinking (SteerCutAfter.resolve);
    # the global and its name when it can't be resolved.
    def steer_cut_after_explained
      SteerCutAfter.resolve(lookup)
    rescue StandardError => e
      unresolved(:steer_cut_after_unresolved, e, [SteerCut.cut_after, "steer.cut_after"])
    end

    # The LLM context strategy with where each value came from
    # (LLMContextStrategy.explain) under the session's +args+
    # (LLMContextOverride#resolve_args), nil when it can't be resolved.
    def llm_context_explained(args)
      LLMContextStrategy.explain(lookup, **args)
    rescue StandardError => e
      unresolved(:llm_context_unresolved, e, nil)
    end

    # The LLM context layers its turns run under; [] when they can't be
    # resolved.
    def llm_context_layers(args)
      LLMContextStrategy.resolve(lookup, **args).active_layers
    rescue StandardError => e
      unresolved(:llm_context_unresolved, e, [])
    end

    # models:/hosts: window_tokens (ContextWindow.setting), nil when unset.
    def window_setting
      ContextWindow.setting(lookup)
    rescue StandardError => e
      unresolved(:window_unresolved, e, nil)
    end

    # The window config.yml gives this model or its host
    # (ContextWindow.setting), never asking a server: a session loaded on
    # it (Engine#session=, before a worker's Bridge serves). nil when none.
    def configured_context_window = ContextWindow.setting(lookup)

    # The window known without probing the running server: a fresh model-list
    # answer first, then models:/hosts: window_tokens. A model switch uses this
    # so inspecting a budget never makes a /props request.
    def switch_context_window
      if registry && entry && respond_to?(:bare)
        adapter = registry.adapter_for(entry)
        if adapter.respond_to?(:models_if_fresh)
          models = adapter.models_if_fresh
          info = models&.find { |candidate| candidate.id.to_s.casecmp?(bare.to_s) }
          return info.context_window if info&.context_window
        end
      end
      window_setting
    rescue StandardError
      window_setting
    end

    # The window as its loop would see it (ChatLoop#context_window: a remote
    # chat host has no /props, only its model list); nil when it can't be
    # resolved.
    def context_window
      client = self.client
      adapter = nil
      if entry.chat?
        adapter = registry.adapter_for(entry)
        client = nil if adapter.remote?
      end
      ContextWindow.resolve(client: client, model: bare, adapter: adapter, setting: ContextWindow.setting(lookup))
    rescue StandardError => e
      unresolved(:window_unresolved, e, nil)
    end

    # Its price on its host (hosts.<name>.models.<id>.price), by the id
    # asked for, never the one served; nil when none.
    def price
      entry.models&.dig(bare.to_s.strip.downcase)&.price
    rescue StandardError => e
      unresolved(:price_unresolved, e, nil)
    end

    # [served, +asked+] from llama.cpp's /props (one short cached probe),
    # [nil, nil] for a remote chat host, without an answer, or when it
    # can't be asked.
    def served_from_props(asked)
      if entry.chat? && registry.adapter_for(entry).remote?
        return [nil, nil]
      end

      served = ServedModel.from_props(client.server_props(model: bare))
      served ? [served, asked] : [nil, nil]
    rescue StandardError => e
      # The model resolved; asking its server failed (its /props, its adapter).
      unresolved(:served_probe_failed, e, [nil, nil])
    end

    # The host whose hosts.<name>.models.<id>.served names +served+
    # (ServedModel.expected_by), nil when none does.
    def served_expected_by(served)
      ServedModel.expected_by(target, served)
    rescue StandardError => e
      unresolved(:served_unresolved, e, nil)
    end

    # What a local native host's cached /props names when it isn't the
    # model asked for; nil for a chat or remote host, or before any probe.
    def prompt_served
      return nil if entry.nil? || entry.chat? || entry.remote? || !client.respond_to?(:cached_server_props)

      served = ServedModel.from_props(client.cached_server_props(model: bare))
      served if ServedModel.differs?(bare, served)
    rescue StandardError => e
      unresolved(:served_unresolved, e, nil)
    end

    # Whether it sees images (VisionSupport.for) under +profile+.
    def vision_support(profile, list: true)
      VisionSupport.for(lookup, profile: profile, adapter: list ? vision_adapter : nil)
    end

    # A chat host's adapter (what it says of images), nil on a native host.
    def vision_adapter
      entry.chat? ? registry.adapter_for(entry) : nil
    rescue StandardError => e
      unresolved(:vision_adapter_unresolved, e, nil)
    end

    # Which prompt profile it gets (ModelProfile.resolve: may probe /props).
    # Not cached here. Raises.
    # @return [ModelProfile::Resolution]
    def profile_resolution
      ModelProfile.resolve(names: names, entry: entry, client: client, bare_model: bare, models: lookup.models)
    end

    # See Unresolved.fallback.
    def unresolved(event, error, value) = EffectiveModel::Unresolved.fallback(event, self, error, value)
    private :unresolved

    # The name, typed name and host only: the default would print the
    # registry and the client into any error message.
    def inspect = "#<Samagotchi::EffectiveModel #{name.inspect} typed=#{typed.inspect} host=#{entry&.name.inspect}>"
    alias_method :to_s, :inspect
  end

  class EffectiveModel
    # The fallback an effective model's reader gives when its setting
    # can't be resolved, with a log line: WARN the first time per process
    # for an (event, model, error class), DEBUG after. The session state is
    # read on every Bridge /state and SSE reset, so a broken host config
    # would otherwise WARN per poll.
    module Unresolved
      @seen = Set.new
      @mutex = Mutex.new

      # @param event [Symbol] the log event (<setting>_unresolved)
      # @param model [EffectiveModel, String] the model (or its name)
      # @param error [StandardError]
      # @return +value+
      def self.fallback(event, model, error, value)
        name = model.respond_to?(:name) ? model.name : model.to_s
        first = @mutex.synchronize { @seen.add?([event, name, error.class.name]) }
        # The id sent when the model resolved; for a name alone nothing is known
        # (no #turn_ref: this is the error path, and that can raise).
        asked = model.target&.bare_model if model.respond_to?(:target)
        fields = { **AnsweredModel.of(asked: asked, configured: name).to_fields, error: error.class.name, msg: error.message.to_s[0, 200] }
        first ? Log.warn(:model, event.to_s, **fields) : Log.debug(:model, event.to_s, **fields)
        value
      end

      # Forget what was logged (specs).
      def self.reset! = @mutex.synchronize { @seen.clear }
    end
  end
end
