# frozen_string_literal: true

require_relative "effective_model"
require_relative "llm_context_override"
require_relative "log"
require_relative "session_model_name"
require_relative "send_command/vision"
require_relative "thinking"
require_relative "vision_context"

module Samagotchi
  # What a model switch changes in the session's own settings. The lines are
  # for the confirm or a notice; #changes carries the values Apply writes.
  # Only values set on the session itself participate: a model's, host's or
  # global default follows the new model without a line.
  module ModelSwitchEffects
    ALIAS_LEVEL_UNSET = Object.new.freeze

    # One setting change and the line that describes it.
    Change = Data.define(:line, :thinking, :budget_tokens, :alias_level) do
      def initialize(line:, thinking: nil, budget_tokens: nil, alias_level: nil)
        super
      end
    end

    # An Array of lines with the changes beside them. Array equality keeps
    # the simple `for(...) == ["line"]` API pleasant in specs and callers.
    class EffectSet < Array
      attr_reader :changes

      def initialize(lines = [], changes = [])
        super(lines)
        @changes = changes.freeze
      end

      def lines = to_a
    end

    # The small engine-shaped adapter Continue needs: its previous session's
    # own values and the registry used to resolve the new link's model.
    class SessionContext
      attr_reader :session, :host_registry

      def initialize(session, registry)
        @session = session
        @host_registry = registry
      end

      def thinking_override = session.thinking
      def llm_context_override = session.llm_context
    end

    module_function

    # A session-based entry point for Continue and other spawn-time paths.
    def for_session(session, target, registry: HostRegistry.current, explicit: true, label: nil, probe: true,
                    resolved_ref: nil, alias_level: ALIAS_LEVEL_UNSET)
      if resolved_ref && !target.is_a?(EffectiveModel)
        choice = target.is_a?(ModelChoice) ? target : ModelChoice.new(name: target.to_s, typed: target.to_s)
        target = EffectiveModel.of_resolved(registry, choice, resolved_ref)
      end
      self.for(SessionContext.new(session, registry), target, explicit: explicit, label: label, probe: probe,
               alias_level: alias_level)
    rescue StandardError => e
      Log.warn(:model, "model_switch_effects_unresolved", error: e.class.name, message: e.message)
      EffectSet.new
    end

    # The lines and setting changes for switching to +target+. +target+ may
    # be a model name, a ModelChoice, or an already resolved EffectiveModel.
    # +explicit+ is true for a person/flag choosing an alias; an inherited or
    # served ref does not clear a session choice merely because its alias has
    # a configured thinking level.
    def for(engine, target, explicit: true, label: nil, probe: true, current: nil, alias_level: ALIAS_LEVEL_UNSET)
      own_thinking = Thinking.session_level(engine.thinking_override)
      own_budget = engine.llm_context_override&.budget_tokens
      image_count = engine.is_a?(SessionContext) ? 0 : conversation_image_count(engine)
      settings = !own_thinking.nil? || positive_budget?(own_budget)
      return EffectSet.new unless settings || image_count.positive?

      model = resolve_target(engine, target)
      configured = VisionSupport.configured(model.lookup) if image_count.positive? && model.is_a?(EffectiveModel)
      needs_list = settings || (image_count.positive? && model.is_a?(EffectiveModel) && model.chat? && configured.nil?)
      listing = prime_target_list(engine, model) if probe && needs_list
      unavailable = listing == :unavailable

      changes = []
      if image_count.positive? && model.is_a?(EffectiveModel)
        image = image_change(engine, model, image_count, label, listing: listing, probe: probe, current: current, forgets: true)
        changes << image if image
      end
      if own_thinking
        alias_change = explicit ? alias_change(model, engine, own_thinking, label, alias_level: alias_level) : nil
        # nil when the level already fits: nothing to add.
        change = alias_change || (thinking_change(model, own_thinking, label) unless unavailable)
        changes << change if change
      end
      # Its window may be the config's: known whatever the listing said.
      budget_change = budget_change(model, own_budget, label)
      changes << budget_change if budget_change
      EffectSet.new(changes.map(&:line), changes)
    rescue StandardError => e
      # A missing listing or an unreadable old session value stays on the
      # existing send-time mapping and refusal notices.
      Log.warn(:model, "model_switch_effects_unresolved", error: e.class.name, message: e.message)
      EffectSet.new
    end

    # What to say when a served model's host loaded another one by itself:
    # nobody picked it, so the session's settings stay as they are and there
    # is nothing to apply. An own budget over the new window (the turns count
    # against the smaller of the two, ContextStatus), and images it can't
    # see. An own thinking level it doesn't offer is said by the first
    # request (ThinkingNotices#thinking_mapped). Reads what is known, no request.
    # @param model [EffectiveModel] the model the host serves now
    # @param label [String] its id
    # @param current [EffectiveModel] the one before
    # @return [Array<String>]
    def served_lines(engine, model, label:, current:)
      images = conversation_image_count(engine)
      image = image_change(engine, model, images, label, listing: nil, probe: false, current: current, forgets: false) if images.positive?
      own_budget = engine.llm_context_override&.budget_tokens
      window = window_under(model, own_budget)
      budget = "#{label}'s window is #{tokens_text(window)}: your budget #{tokens_text(own_budget)} stays, but the window is the limit" if window
      [image&.line, budget].compact
    rescue StandardError => e
      Log.warn(:model, "served_lines_unresolved", error: e.class.name, message: e.message)
      []
    end

    # Write the computed changes through the Engine's normal setting setters.
    def apply(engine, effects)
      values = changed_values(effects, engine.llm_context_override)
      engine.thinking_override = values[:thinking] if values.key?(:thinking)
      engine.llm_context_override = values[:llm_context] if values.key?(:llm_context)
      effects
    end

    # Use the computed changes for this run only (a one-shot resume's
    # --model): the session keeps its own values.
    def apply_for_run(engine, effects)
      engine.use_for_run(**changed_values(effects, engine.llm_context_override))
      effects
    end

    # Apply the same changes to a SessionSetup before a continued/new link is
    # spawned. The setup is immutable, so return the updated value.
    def apply_to_setup(setup, effects)
      setup.with(**changed_values(effects, setup.llm_context))
    end

    # The settings +effects+ change with their new values (thinking: nil when
    # it is cleared), the budget laid over +llm_context+; the others are left out.
    def changed_values(effects, llm_context)
      effects.changes.each_with_object({}) do |change, values|
        values[:thinking] = change.thinking == :clear ? nil : change.thinking if change.thinking
        values[:llm_context] = (llm_context || LLMContextOverride.new).with(budget_tokens: change.budget_tokens) if change.budget_tokens
      end
    end
    private_class_method :changed_values

    # Post each line as a model hook notice.
    def announce(engine, effects) = engine.announce_model_switch_effects(effects.lines)

    # Fill the target adapter's fresh-list cache with the registry's bounded
    # probe. :ready allows list-derived effects; :unavailable suppresses the
    # thinking ones after a failed, empty, or recent-failure read; :unprimed is
    # a host with no such list (a native one). Alias clearing and a window from
    # config.yml are known independently. The read never raises into the
    # command.
    def prime_target_list(engine, model)
      registry = registry_for(engine, model)
      return :unprimed unless registry.respond_to?(:adapter_for) && registry.respond_to?(:probe_models)
      return :unprimed unless model.respond_to?(:entry) && model.respond_to?(:bare)
      # A native host has no adapter: nothing to list its models' levels with.
      return :unprimed if model.respond_to?(:chat?) && !model.chat?

      adapter = registry.adapter_for(model.entry)
      return :unprimed unless adapter.respond_to?(:models_if_fresh) && adapter.respond_to?(:model_list_probe_needed?) &&
                              adapter.respond_to?(:store_models!) && adapter.respond_to?(:record_model_list_failure!)

      fresh = adapter.models_if_fresh
      return :unavailable if fresh && fresh.empty?
      return :ready if fresh
      return :unavailable unless adapter.model_list_probe_needed?

      models = registry.probe_models(model.entry)
      if models.empty?
        adapter.record_model_list_failure!
        :unavailable
      else
        adapter.store_models!(models)
        :ready
      end
    rescue StandardError # degrade-ok: a failed probe keeps the send-time safety net
      adapter.record_model_list_failure! if adapter && adapter.respond_to?(:record_model_list_failure!)
      :unavailable
    end
    private_class_method :prime_target_list

    def conversation_image_count(engine)
      return 0 unless engine.respond_to?(:session) && engine.session

      engine.session.messages.sum do |message|
        ImagePlan::ROLES.include?(message[:role].to_s) ? Array(message[:images]).size : 0
      end
    end
    private_class_method :conversation_image_count

    # What the switch means for the conversation's images: they turn into text
    # lines, or they are tried again on a model whose provider refused them.
    # nil when neither is new.
    # @param forgets [Boolean] whether this road forgets the target's refusal:
    #   an applied /model does, a host's own change doesn't
    def image_change(engine, model, count, label, listing:, probe:, current:, forgets:)
      list = listing == :ready || (!probe && fresh_list?(model))
      answer = (engine.image_refusal_answer(model) unless forgets) || SendCommand::Vision.answer_for(model, list: list)
      images = "the #{count} #{count == 1 ? "image" : "images"} in this conversation will be sent as"
      name = label_for(model, nil, label)
      unless answer.no?
        refusal = engine.image_refusal(model) if forgets
        again = count == 1 ? "an image again" : "images again"
        return refusal && Change.new(line: "#{name} refused images at #{refusal.clock}: #{images} #{again}.")
      end
      return if current_known_no?(engine, current, probe)

      Change.new(line: "#{name} can't see images (#{answer.reason}): #{images} text lines saying 'not sent'.")
    end
    private_class_method :image_change

    def current_known_no?(engine, current, probe)
      current = current.call if current.respond_to?(:call)
      current ||= engine.effective_model if engine.respond_to?(:effective_model)
      return false unless current.is_a?(EffectiveModel)
      return true if engine.image_refusal(current)

      configured = VisionSupport.configured(current.lookup)
      current_listing = prime_target_list(engine, current) if probe && current.chat? && configured.nil?
      current_list = current_listing == :ready || (!probe && fresh_list?(current))
      SendCommand::Vision.answer_for(current, list: current_list).no?
    rescue StandardError => e
      Log.warn(:model, "model_switch_current_vision_unresolved", error: e.class.name, message: e.message)
      false
    end
    private_class_method :current_known_no?

    def fresh_list?(model)
      return false unless model.chat?

      adapter = model.vision_adapter
      adapter.respond_to?(:models_if_fresh) && !adapter.models_if_fresh.nil?
    end
    private_class_method :fresh_list?

    def resolve_target(engine, target)
      return target if target.is_a?(EffectiveModel) || target.respond_to?(:thinking_effort_answer)

      choice = target.is_a?(ModelChoice) ? target : ModelChoice.new(name: target.to_s, typed: target.to_s)
      return engine.effective_model(choice) if engine.respond_to?(:effective_model)

      EffectiveModel.of(engine.host_registry, choice)
    end
    private_class_method :resolve_target

    def label_for(model, target, label)
      return label.to_s unless label.nil?
      return target.to_s if target.is_a?(String) || target.is_a?(Symbol)
      return model.typed.to_s unless model.typed.to_s.empty?

      model.name.to_s
    end
    private_class_method :label_for

    def registry_for(engine, model)
      return engine.host_registry if engine.respond_to?(:host_registry)
      return model.registry if model.respond_to?(:registry)

      nil
    end
    private_class_method :registry_for

    def alias_change(model, engine, own, label, alias_level: ALIAS_LEVEL_UNSET)
      registry = registry_for(engine, model)
      return nil unless registry

      alias_name = model.typed.to_s.empty? ? label_for(model, nil, label) : model.typed
      level = if alias_level.equal?(ALIAS_LEVEL_UNSET)
                SessionModelName.alias_thinking(alias_name, env: registry.env, hosts: registry.entries)
              else
                alias_level
              end
      return nil unless level

      explained = if model.respond_to?(:thinking_explained)
                    begin
                      model.thinking_explained(own: nil)
                    rescue StandardError # degrade-ok: an unreadable explanation only omits the override suffix
                      nil
                    end
                  end
      line = SessionModelName.thinking_cleared_note(old: own, name: alias_name, level: level, explained: explained)
      Change.new(line: line, thinking: :clear, alias_level: level)
    end
    private_class_method :alias_change

    def thinking_change(model, own, label)
      return unless model.respond_to?(:thinking_effort_answer)

      answer = model.thinking_effort_answer
      levels = Thinking.model_levels(model, answer)
      return unless levels

      if own == :off && levels[:always_thinks]
        offered = levels[:levels].to_a.map(&:to_sym).select { |level| Thinking::EFFORTS.include?(level) }
        offered = answer.efforts if offered.empty? && answer&.efforts
        sent = Thinking.sent_level(:off, offered, mandatory: true)
        return unless sent

        text = "#{label_for(model, nil, label)} always thinks; your thinking off becomes #{sent} (its lowest)"
        return Change.new(line: text, thinking: sent)
      end

      # An unlisted or failed list is not enough to rewrite a stored choice:
      # the existing send-time mapping and its notice remain the safety net.
      return unless answer&.why.to_s == "not_offered" && Thinking::EFFORTS.include?(own)
      return if levels[:levels].to_a.map(&:to_sym).include?(own)

      sent = levels.dig(:runs_at, own.to_s)&.to_sym || Thinking.sent_level(own, answer.efforts)
      return unless sent && sent != own

      text = "#{own} isn't offered by #{label_for(model, nil, label)}; your thinking #{own} becomes #{sent}"
      Change.new(line: text, thinking: sent)
    end
    private_class_method :thinking_change

    def budget_change(model, own_budget, label)
      tokens = window_under(model, own_budget)
      return unless tokens

      LLMContextStrategy.check_budget(tokens)
      text = "your budget #{tokens_text(own_budget)} becomes #{tokens_text(tokens)}, #{label_for(model, nil, label)}'s window"
      Change.new(line: text, budget_tokens: tokens)
    rescue StandardError # degrade-ok: an unreadable or invalid window keeps the stored budget
      # An unreadable window or one outside the session budget grammar keeps
      # the stored budget and the existing context behavior.
      nil
    end
    private_class_method :budget_change

    # +model+'s window when it is known and smaller than +own_budget+, else nil.
    def window_under(model, own_budget)
      return unless positive_budget?(own_budget)
      return unless model.respond_to?(:switch_context_window) || model.respond_to?(:context_window)

      window = model.respond_to?(:switch_context_window) ? model.switch_context_window : model.context_window
      tokens = window.respond_to?(:tokens) ? window.tokens : window
      tokens if positive_budget?(tokens) && own_budget > tokens
    end
    private_class_method :window_under

    def positive_budget?(value)
      value.is_a?(Integer) && value.positive?
    end
    private_class_method :positive_budget?

    def tokens_text(value)
      value = value.to_i
      return value.to_s unless value >= 1000 && (value % 1000).zero?

      "#{value / 1000}K"
    end
    private_class_method :tokens_text
  end
end
