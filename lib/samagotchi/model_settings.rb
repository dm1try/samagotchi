# frozen_string_literal: true

require_relative "config"
require_relative "llm_context_strategy"
require_relative "reasoning_history"

module Samagotchi
  # One config.yml models: entry (per-model settings keyed by model id or
  # alias), parsed and checked; ModelSettings.all holds them by
  # downcased key. Each field is nil when unset: profile kept as written
  # (downcased; ModelProfile.resolve validates it), vision true/false,
  # sampling a request-field map, thinking a level, reasoning_history a
  # ReasoningHistory level, window_tokens, steer_cut_after whole seconds
  # (0 = never, SteerCutAfter), and the
  # LLM context strategy, apply rule, budget and cut (LLMContextStrategy).
  # The same per-model fields a hosts: entry carries (HostConfig).
  ModelSettings = Data.define(:profile, :vision, :sampling, :thinking, :reasoning_history, :window_tokens, :steer_cut_after,
                              :llm_context_strategy, :llm_context_apply, :llm_context_budget_tokens, :llm_context_cut) do
    # Every field may be left out (nil).
    def initialize(**fields)
      super(**members.to_h { |m| [m, nil] }, **fields)
    end

    # The top-level `models:` map: per-model settings keyed by model id or
    # alias (downcased), e.g. `models: {my-alias: {profile: qwen36}}`, each a
    # ModelSettings; an entry that is not a map is skipped.
    # @return [Hash{String => ModelSettings}]
    def self.all(env: ENV, path: ConfigFile.global_path(env: env))
      data = ConfigFile.read_yaml(env: env, path: path)
      raw = data[ConfigFile::MODELS_KEY] if data.is_a?(Hash)
      return {} unless raw.is_a?(Hash)

      raw.each_with_object({}) do |(k, v), result|
        key = k.to_s.strip.downcase
        settings = parse(key, v)
        result[key] = settings if settings
      end
    rescue StandardError # degrade-ok: Config↔Log: Log resolves its file and level through Config
      {}
    end

    # The first +names+ (model as typed, alias-resolved, bare, …) whose
    # models: entry sets +field+ (a ModelSettings member; another name
    # raises ArgumentError): a ModelSetting (key, value), or nil.
    # VisionSupport and SamplingSettings look a model up the same way.
    # @param models [Hash{String => ModelSettings}, nil] .all by default
    # @return [ModelSetting, nil]
    def self.find(names, field, models: nil)
      raise ArgumentError, "unknown models: field #{field.inspect}" unless members.include?(field)

      models ||= all
      Array(names).map { |name| name.to_s.strip.downcase }.reject(&:empty?).uniq.each do |key|
        value = models[key]&.public_send(field)
        return ModelSetting.new(key: key, value: value) unless value.nil?
      end
      nil
    end

    # A models: entry as written, or nil when it is not a map (or the key is
    # blank). A bad value warns, naming the entry, and is left unset.
    # @param key [String] the downcased model id or alias
    # @param raw [Hash] string or symbol keys
    # @return [ModelSettings, nil]
    def self.parse(key, raw)
      return nil if key.to_s.empty? || !raw.is_a?(Hash)

      value = ->(name) { raw.key?(name.to_s) ? raw[name.to_s] : raw[name.to_sym] }
      where = "models: #{key}"
      profile = value.call(:profile).to_s.strip.downcase
      new(profile: profile.empty? ? nil : profile,
          vision: ConfigFile.vision_flag(value.call(:vision), where),
          sampling: ConfigFile.sampling_map(value.call(:sampling), where),
          thinking: Thinking.level(value.call(:thinking), where),
          reasoning_history: ReasoningHistory.level(value.call(:reasoning_history), where),
          window_tokens: ConfigFile.window_tokens(value.call(:window_tokens), where),
          steer_cut_after: SteerCutAfter.seconds(value.call(:steer_cut_after), where),
          llm_context_strategy: LLMContextStrategy.parse(value.call(LLMContextStrategy::KEY), where),
          llm_context_apply: LLMContextStrategy.parse_apply(value.call(LLMContextStrategy::APPLY_KEY), where),
          llm_context_budget_tokens: LLMContextStrategy.parse_budget(value.call(LLMContextStrategy::BUDGET_KEY), where),
          llm_context_cut: LLMContextStrategy.parse_cut(value.call(LLMContextStrategy::CUT_KEY), where))
    end
  end

  # One field ModelSettings.find found: the models: key that set it
  # and its value.
  ModelSetting = Data.define(:key, :value)
end
