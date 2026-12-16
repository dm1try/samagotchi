# frozen_string_literal: true

require_relative "../config"
require_relative "../degrade"
require_relative "../effective_model"
require_relative "../model_catalog"
require_relative "../model_profile"
require_relative "../model_settings"
require_relative "../sampling_settings"
require_relative "../system_one/client"
require_relative "../toolkit"
require_relative "../toolkit_suggest"

module Samagotchi
  module Web
    # Model and toolkit listings for the start page's pickers.
    module ModelRoutes
      # Kits the web never offers: a delegate child's, and ToolkitSuggest's
      # defer sentinel.
      PICKER_HIDDEN_KITS = [Toolkit::CHILD, ToolkitSuggest::UNDECIDED].freeze

      private

      def handle_models(_req)
        default = Degrade.call(:web, "default_model_unresolved") { ModelProfile.required_model_name }
        warnings = []
        aliases = []
        results = nil
        begin
          registry = host_registry
          results = await_model_lists(registry)
          warnings << "the hosts are still listing their models" if results.nil?
          listing = results && ModelCatalog.listing(results, registry: registry)
          warnings.concat(listing.warnings) if listing
          # The web's spelling, the served rows, the default (ModelCatalog.web_models).
          models, default = ModelCatalog.web_models(listing, registry: registry, default: default)
          aliases = ModelCatalog.aliases(registry, results: results)
        rescue StandardError => e
          warnings << e.message
        end
        models ||= default ? [{ name: default, host: nil, id: default }] : []
        thinking_levels = []
        infos = model_infos(results)
        add_sampling(models + aliases.reject { |model| model[:unknown] }, registry, infos, thinking_levels)
        payload = { default: default, models: models, aliases: aliases, thinking_levels: thinking_levels,
                    default_host: registry&.default_entry&.name }
        payload[:warning] = warnings.join("; ") unless warnings.empty?
        toolkits = toolkits_listing(registry)
        payload[:toolkits] = toolkits if toolkits
        json_response(200, payload)
      end

      # The start page's toolkit picker: {default:, suggest:, kits: [{name,
      # description?, closed?, tools?}]}. Built-in and config kits only, less
      # PICKER_HIDDEN_KITS and any kit a new session would refuse or that doesn't resolve; the default always
      # listed; a closed kit carries closed: true and its tools:. +suggest+: "on" when the worker would ask
      # (toolkit.suggest.mode on, a System 1 host, at least 2 described
      # candidates), else the mode ("audit") or "off". nil when it can't be
      # read: the picker stays hidden.
      def toolkits_listing(registry)
        default = Toolkit.configured.name
        config = Toolkit.config_kits
        kits = Toolkit.kits(config: config)
        listed = kits.values.filter_map do |kit|
          next if PICKER_HIDDEN_KITS.include?(kit.name) || !ToolkitSuggest.resolves?(kit.name, kits)
          next unless new_session_kit?(kit.name, config)

          entry = kit.description.to_s.empty? ? { name: kit.name } : { name: kit.name, description: kit.description }
          entry.merge!(closed: true, tools: kit.tools) if kit.closed
          entry
        end
        listed.unshift({ name: default }) if listed.none? { |kit| kit[:name] == default }
        { default: default, suggest: toolkit_suggest_mode(registry, kits, default), kits: listed }
      rescue StandardError => e
        Log.warn(:web, "toolkits_listing_failed", error: e.class.name, msg: e.message)
        nil
      end

      def new_session_kit?(name, config)
        Toolkit.check_new!(Toolkit.new(name: name), config: config)
        true
      rescue Toolkit::Refused
        false
      end

      def toolkit_suggest_mode(registry, kits, default)
        mode = Config.get("toolkit.suggest.mode").to_s.strip.downcase
        return mode == "audit" ? "audit" : "off" unless mode == "on"
        return "off" if ToolkitSuggest.candidates(kits, default_name: default).size < 2
        return "off" unless SystemOne::Client.from_config(host_registry: registry, mode: "on", tag: :toolkit)

        "on"
      end

      # Each model's configured sampling as /model words it ("temperature=0.6
      # (hosts.work)"), on the models that have some: the picker's tooltip;
      # and each model's LLM context (LLMContextStrategy::Explained#summary).
      # A config that can't be read leaves the list as it is.
      def add_sampling(models, registry, infos = {}, thinking_levels = [])
        Degrade.call(:web, "model_sampling_unreadable") do
          return if registry.nil? || models.empty?

          settings = ModelSettings.all
          models.each do |model|
            effective = EffectiveModel.of(registry, ModelChoice.new(name: model[:name], typed: model[:name]), models: settings)
            summary = SamplingSettings.summary(effective.lookup)
            model[:sampling] = summary if summary
            add_llm_context(model, effective)
            add_thinking(model, effective, infos, thinking_levels)
            add_effort(model, effective) if model.key?(:ref)
          end
        end
      end

      # A successful /api/models answer, indexed by host and bare id. This
      # stays separate from the worker adapter's cache and settled answer.
      def model_infos(results)
        return {} unless results

        results.each_with_object({}) do |(host, listing), index|
          next if listing.error

          index[host] = Array(listing.models).to_h { |info| [info.id.to_s.downcase, info] }
        end
      end

      # The LLM context +model+ starts under (the start page's ⚙ panel);
      # one that can't be read leaves this model without (the key absent),
      # not the others.
      def add_llm_context(model, effective)
        explained = effective.llm_context_explained({})
        model[:llm_context] = explained.summary(nil) if explained
      end

      # The thinking level +model+ starts at, with where it came from (the
      # start page's ⚙ panel; SettingExplained#summary, no session); one
      # that can't be read leaves this model without (the key absent).
      def add_thinking(model, effective, infos, thinking_levels)
        explained = Degrade.call(:model, "thinking_unresolved", model: effective.name) do
          Thinking.explain(effective.lookup, session: nil)
        end
        return unless explained

        model[:thinking] = explained.summary
        host = effective.entry&.name
        return if model[:host].nil? || host.nil? || !infos.key?(host)

        info = infos[host][effective.bare.to_s.downcase]
        answer = Thinking::EffortAnswer.new(efforts: info&.efforts,
                                            why: info&.efforts ? :not_offered : :unlisted,
                                            default_effort: info&.default_effort)
        entry = Thinking.model_levels(effective, answer, level: explained.level)
        return unless entry

        levels_at = thinking_levels.index(entry)
        unless levels_at
          levels_at = thinking_levels.length
          thinking_levels << entry
        end
        model[:thinking] = explained.summary.merge(levels_at: levels_at)
      end

      # The level the alias starts at, taking a sampling effort before the
      # configured thinking level. The picker uses it as its right-hand
      # label; the sampling summary remains the row's tooltip.
      def add_effort(model, effective)
        sampling = effective.sampling
        reasoning = sampling[:reasoning]
        output_config = sampling[:output_config]
        effort = sampling[:reasoning_effort] || (reasoning[:effort] if reasoning.is_a?(Hash))
        effort ||= output_config[:effort] if effective.entry.api&.to_sym == :anthropic && output_config.is_a?(Hash)
        effort ||= effective.thinking(own: nil)
        return if effort.to_s.empty? || effort.to_s == "default"

        model[:effort] = effort.to_s
      end
    end
  end
end
