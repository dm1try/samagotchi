# frozen_string_literal: true

require_relative "cache_confirm"
require_relative "session_model_name"

module Samagotchi
  # Cache cost of changing names while staying on the same resolved model.
  module ModelAliasSwitch
    module_function

    def announce(engine, from_ref:, from_name:, from_typed:)
      to_ref = engine.effective_model_ref
      to_typed = engine.typed_model_name
      registry = engine.host_registry
      old_alias = SessionModelName.alias_for(from_typed, from_ref, env: registry.env, hosts: registry.entries)
      new_alias = SessionModelName.alias_for(to_typed, to_ref, env: registry.env, hosts: registry.entries)
      return if to_ref == from_ref && (from_typed == to_typed || !(old_alias || new_alias))

      engine.announce_model_switch(from: old_alias || from_name, to: new_alias || engine.effective_model_name)
    end

    def cost(engine, name, ref, explicit: false)
      current_name = engine.typed_model_name
      return nil unless engine.history?

      registry = engine.host_registry
      clear = explicit && engine.thinking_override &&
              SessionModelName.alias_sets_thinking?(name, env: registry.env, hosts: registry.entries)
      return nil if current_name == name && !clear
      return nil unless SessionModelName.alias_for(current_name, ref, env: registry.env, hosts: registry.entries) ||
                        SessionModelName.alias_for(name, ref, env: registry.env, hosts: registry.entries)

      current = yield nil
      target = yield ModelChoice.new(name: name, typed: name)
      own = engine.thinking_override
      target_own = clear ? nil : own
      cache = engine.thinking_cache_cost
      if CacheConfirm::COSTLY.include?(cache) && thinking_fields(current, own, engine) != thinking_fields(target, target_own, engine)
        return cache
      end

      engine.reasoning_history_cache_cost(current.reasoning_history(own: engine.reasoning_history_override),
                                          target.reasoning_history(own: engine.reasoning_history_override))
    end

    def thinking_fields(model, own, engine)
      fields_for_level(model, model.thinking(own: own), engine)
    end

    def fields_for_level(model, level, engine)
      unless model.chat?
        native = Thinking.native(level, engine.profile)
        return [native.system_token, native.prefill]
      end

      adapter = model.registry.adapter_for(model.entry)
      if adapter.respond_to?(:settled_efforts) && adapter.respond_to?(:models_if_fresh)
        settled = adapter.settled_efforts(model.bare)
        if settled || adapter.models_if_fresh
          efforts = settled ? settled.efforts : adapter.efforts(model: model.bare)
          level = Thinking.sent_level(level, efforts)
        end
      end
      fields = adapter.thinking_fields(level)
      keys = model.entry.api.to_s == "anthropic" ? %i[thinking output_config] : %i[reasoning_effort chat_template_kwargs]
      compact(merge(fields, model.sampling.slice(*keys)))
    end

    # Different requested levels can send the same fields after mapping and
    # sampling overrides, so switching between them need not cost the cache.
    def same_thinking?(model, from, to, engine)
      fields_for_level(model, from, engine) == fields_for_level(model, to, engine)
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
