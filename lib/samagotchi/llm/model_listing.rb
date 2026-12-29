# frozen_string_literal: true

require_relative "../log"
require_relative "../thinking"

module Samagotchi
  module LLM
    # A model a host lists. Unknown fields are nil.
    ModelInfo = Data.define(:id, :context_window, :supports_tools, :raw) do
      def self.find(models, id)
        name = id.to_s
        models.find { |info| info.id == name } || models.find { |info| info.id.casecmp?(name) }
      end

      # Whether a Splash server lists it.
      def splash? = raw.is_a?(Hash) && raw["owned_by"] == "splash"

      # true when the list says the model takes images, false when it says
      # it doesn't, else nil: OpenRouter's architecture.input_modalities,
      # Anthropic's capabilities.image_input.supported, Splash's top-level
      # input_modalities or vision, Fireworks' supports_image_input,
      # llama.cpp's "multimodal" capability.
      def image_input
        return nil unless raw.is_a?(Hash)

        modalities = raw.dig("architecture", "input_modalities")
        return modalities.include?("image") if modalities.is_a?(Array)

        capabilities = raw["capabilities"]
        supported = capabilities.dig("image_input", "supported") if capabilities.is_a?(Hash)
        return supported if [true, false].include?(supported)
        return raw["input_modalities"].include?("image") if raw["input_modalities"].is_a?(Array)
        return raw["vision"] if [true, false].include?(raw["vision"])
        return raw["supports_image_input"] if [true, false].include?(raw["supports_image_input"])
        return true if capabilities.is_a?(Array) && capabilities.include?("multimodal")

        nil
      end

      # OpenRouter's reasoning.supported_efforts, Splash's reasoning.efforts,
      # or Messages' adaptive thinking and effort capabilities. Budget-only
      # Messages thinking accepts every level; nil means the list doesn't say.
      def efforts
        return nil unless raw.is_a?(Hash)

        reasoning = raw["reasoning"]
        list = reasoning["supported_efforts"] || reasoning["efforts"] if reasoning.is_a?(Hash)
        if !list.is_a?(Array) && raw["capabilities"].is_a?(Hash)
          capabilities = raw["capabilities"]
          types = capabilities.dig("thinking", "types") if capabilities["thinking"].is_a?(Hash)
          if types.is_a?(Hash) && types["adaptive"].is_a?(Hash) && types["adaptive"]["supported"] == false &&
             types["enabled"].is_a?(Hash) && types["enabled"]["supported"] == true
            return Thinking::EFFORTS
          end

          effort = capabilities["effort"]
          if types.is_a?(Hash) && types["adaptive"].is_a?(Hash) && types["adaptive"]["supported"] == true &&
             effort.is_a?(Hash) && effort["supported"] == true
            list = Thinking::EFFORTS.select { |level| effort[level.to_s].is_a?(Hash) && effort[level.to_s]["supported"] == true }
          end
        end
        return nil unless list.is_a?(Array)

        found = Thinking::EFFORTS.select { |level| list.include?(level) || list.include?(level.to_s) }
        found.empty? ? nil : found
      end

      # OpenRouter's reasoning.mandatory: true means the model always thinks.
      def thinking_mandatory
        return false unless raw.is_a?(Hash)

        reasoning = raw["reasoning"]
        reasoning.is_a?(Hash) && reasoning["mandatory"] == true
      end

      # OpenRouter's reasoning.default_effort or Splash's reasoning.default,
      # unless the model's default is disabled or the value isn't an effort.
      def default_effort
        return nil unless raw.is_a?(Hash)

        reasoning = raw["reasoning"]
        return nil unless reasoning.is_a?(Hash) && reasoning["default_enabled"] != false

        [reasoning["default_effort"], reasoning["default"]]
          .find { |effort| Thinking::EFFORTS.include?(effort.to_s.to_sym) }
          &.then { |effort| effort.to_s.to_sym }
      end
    end

    # A chat adapter's model list, kept per models_ttl: what #context_window
    # and #image_input read. The adapter defines #list_models (its wire's
    # GET) and calls #init_model_listing from its initializer.
    module ModelListing
      # The offered efforts (nil if unknown) and why a mapped level is sent.
      EffortAnswer = Thinking::EffortAnswer

      # The window (tokens) the host lists for +model+, or nil. The list is
      # read once per models_ttl; a failed listing answers from the last good
      # list, else nil.
      def context_window(model:)
        listed_model(model)&.context_window
      rescue StandardError
        nil
      end

      # Whether the host's list says +model+ takes images (ModelInfo#image_input),
      # or nil when it doesn't say or the listing fails.
      def image_input(model:)
        listed_model(model)&.image_input
      rescue StandardError
        nil
      end

      # Only the fresh list: this lookup never causes a GET.
      def efforts(model:)
        models = models_if_fresh
        return nil unless models

        ModelInfo.find(models, model)&.efforts
      end

      # The answer pinned for this model for the worker's life, so a list
      # refresh cannot change request fields and break the prompt cache.
      def settled_efforts(model)
        @models_mutex.synchronize { @settled_efforts[model.to_s] }
      end

      # Pin a fresh or server-window answer, including unknown; a failed
      # listing stays unpinned so a later turn can settle it after recovery.
      def settle_efforts(model, server:)
        existing = settled_efforts(model)
        return existing if existing

        fresh = models_if_fresh
        answer = if server
                   EffortAnswer.from_model(nil)
                 elsif fresh
                   EffortAnswer.from_model(ModelInfo.find(fresh, model))
                 else
                   return EffortAnswer.new(efforts: nil, why: :failed, default_effort: nil)
                 end
        @models_mutex.synchronize { @settled_efforts[model.to_s] ||= answer }
      end

      # The cached list while it is fresh (models_ttl), else nil: never a
      # GET (ServedLookup#cached, a Bridge read).
      # @return [Array<ModelInfo>, nil]
      def models_if_fresh
        now = monotonic
        @models_mutex.synchronize { @models if @models_at && (now - @models_at) < @models_ttl }
      end

      # Whether the last read failed and no list has since been stored.
      def list_failed?
        @models_mutex.synchronize { !@models_failure_at.nil? }
      end

      # Whether a bounded probe may read the host again. A fresh list wins;
      # a recent failure backs off for the listing's existing failure TTL.
      # Unlike #list_failed?, this expires and does not treat an old failure
      # as permanent.
      def model_list_probe_needed?
        now = monotonic
        @models_mutex.synchronize do
          fresh = @models_at && (now - @models_at) < @models_ttl
          failed_recently = @models_failure_at && (now - @models_failure_at) < @models_failure_ttl
          !fresh && !failed_recently
        end
      end

      # Record a failed bounded probe in the same failure cache used by
      # #cached_models. The probe adapter has its own failure timestamp, so
      # the target adapter must remember it explicitly.
      def record_model_list_failure!
        @models_mutex.synchronize { @models_failure_at = monotonic }
      end

      # Takes +models+ as the cached list, listed just now elsewhere (the
      # served lookup's probe listing): the window and vision lookups read
      # it without a GET of their own.
      def store_models!(models)
        @models_mutex.synchronize do
          @models = Array(models)
          @models_at = monotonic
          @models_failure_at = nil
        end
      end

      private

      def init_model_listing(models_ttl)
        @models_ttl = models_ttl
        @models_failure_ttl = [models_ttl, 60].min
        @models_mutex = Mutex.new
        @settled_efforts = {}
        @models_failure_at = nil
        @models_failure_logged_at = nil
      end

      # +model+'s entry in the cached list: its exact id, else any case.
      def listed_model(model)
        ModelInfo.find(cached_models, model)
      end

      def model_entries(body)
        return [] unless body.is_a?(Hash)

        entries = body["data"].is_a?(Array) ? body["data"] : body["models"]
        Array(entries).select { |entry| entry.is_a?(Hash) }
      end

      def model_info(raw)
        id = (raw["id"] || raw["model"] || raw["name"]).to_s
        ModelInfo.new(id: id, context_window: window_of(raw), supports_tools: tools_support(raw), raw: raw)
      end

      # The running window when the list says: context_length, context_window,
      # max_model_len, or llama.cpp's meta.n_ctx (not n_ctx_train).
      def window_of(raw)
        [raw["context_length"], raw["context_window"], raw["max_model_len"], raw.dig("meta", "n_ctx")].each do |value|
          return value if value.is_a?(Integer) && value.positive?
        end
        nil
      end

      # Whether the list says the model takes tools: OpenRouter's
      # supported_parameters or llama.cpp's capabilities naming "tools"
      # (true, else nil), or Fireworks' supports_tools (true or false).
      def tools_support(raw)
        return raw["supports_tools"] if [true, false].include?(raw["supports_tools"])

        listed = raw["supported_parameters"] || raw["capabilities"]
        return nil unless listed.is_a?(Array)

        listed.include?("tools") || nil
      end

      def cached_models
        now = monotonic
        @models_mutex.synchronize do
          fresh = @models_at && (now - @models_at) < @models_ttl
          return @models if fresh

          failed_recently = @models_failure_at && (now - @models_failure_at) < @models_failure_ttl
          return @models || [] if failed_recently
        end
        models = list_models
        @models_mutex.synchronize do
          @models = models
          @models_at = monotonic
          @models_failure_at = nil
        end
        models
      rescue StandardError => e
        held = @models_mutex.synchronize do
          @models_failure_at = monotonic
          @models
        end
        log_model_listing_failure(e)
        # A refresh that fails keeps the last good list (a window lookup
        # keeps its answer); with none yet, the failure is the caller's.
        return held if held

        raise
      end

      def log_model_listing_failure(error)
        now = monotonic
        should_log = @models_mutex.synchronize do
          next false if @models_failure_logged_at && (now - @models_failure_logged_at) < @models_ttl

          @models_failure_logged_at = now
          true
        end
        return unless should_log

        host = @host_name.to_s.empty? ? @base_url : @host_name
        Log.warn(:model, "list_failed", host: host, error: error.class.name, msg: error.message.to_s[0, 500])
      end

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
