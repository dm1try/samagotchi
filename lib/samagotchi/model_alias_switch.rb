# frozen_string_literal: true

require_relative "effective_model"
require_relative "cache_confirm"
require_relative "session_model_name"

module Samagotchi
  # Cache cost of changing names while staying on the same resolved model.
  module ModelAliasSwitch
    module_function

    def announce(engine, from_ref:, from_name:, from_typed:)
      to_ref = engine.effective_model_ref
      to_typed = engine.typed_model_name
      old_alias = SessionModelName.alias_for(from_typed, from_ref)
      new_alias = SessionModelName.alias_for(to_typed, to_ref)
      return if to_ref == from_ref && (from_typed == to_typed || !(old_alias || new_alias))

      engine.announce_model_switch(from: old_alias || from_name, to: new_alias || engine.effective_model_name)
    end

    def cost(engine, name, ref)
      current_name = engine.typed_model_name
      return nil unless engine.history?
      return nil if current_name == name
      return nil unless SessionModelName.alias_for(current_name, ref) || SessionModelName.alias_for(name, ref)

      current = yield nil
      target = yield ModelChoice.new(name: name, typed: name)
      own = engine.thinking_override
      cache = engine.thinking_cache_cost
      if CacheConfirm::COSTLY.include?(cache) && thinking_fields(current, own, engine) != thinking_fields(target, own, engine)
        return cache
      end

      engine.reasoning_history_cache_cost(current.reasoning_history(own: engine.reasoning_history_override),
                                          target.reasoning_history(own: engine.reasoning_history_override))
    end

    def thinking_fields(model, own, engine)
      level = model.thinking(own: own)
      return Thinking.native(level, engine.profile).system_token unless model.chat?

      adapter = model.registry.adapter_for(model.entry)
      fields = adapter.thinking_fields(level)
      keys = model.entry.api.to_s == "anthropic" ? %i[thinking output_config] : %i[reasoning_effort chat_template_kwargs]
      compact(merge(fields, model.sampling.slice(*keys)))
    end

    def merge(base, over)
      base.merge(over) { |_key, left, right| left.is_a?(Hash) && right.is_a?(Hash) ? merge(left, right) : right }
    end

    def compact(hash)
      hash.each_with_object({}) do |(key, value), result|
        next if value.nil?

        result[key] = value.is_a?(Hash) ? compact(value) : value
      end
    end
  end
end
