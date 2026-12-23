# frozen_string_literal: true

require_relative "config"
require_relative "setting_explained"

module Samagotchi
  # How much a model thinks: one level per model, host or run, mapped to each
  # backend's own switch. The one place that knows the mapping.
  #
  #   off      thinking off where the backend can do it
  #   minimal through max   the effort a chat host is asked for
  #   default  chi sends nothing: the provider's or template's own default
  #
  # Order (#resolve): the session's own level (/thinking, chi --thinking at
  # start, chi send --new --thinking, the web), then the process default
  # (chi web --thinking / SAMAGOTCHI_THINKING_LEVEL), then
  # models.<key>.thinking, hosts.<name>.thinking, thinking.level in
  # config.yml, then default.
  module Thinking
    EFFORTS = %i[minimal low medium high xhigh max].freeze
    LEVELS = [:off, *EFFORTS, :default].freeze
    DEFAULT = :default

    # Gemma 4 turns thinking on with this token at the start of the system prompt.
    GEMMA_THINK_TOKEN = "<|think|>\n"
    # An empty thought after the Qwen assistant cue: the model answers at once
    # (what the server's own template does with enable_thinking false).
    QWEN_EMPTY_THOUGHT = "<think>\n\n</think>\n\n"
    # An open thought after the Qwen assistant cue, as a Qwen3.5+ template
    # writes it with thinking on: without it Qwen3.6 writes an empty thought
    # at once and never thinks (#opens_thought?).
    QWEN_OPEN_THOUGHT = "<think>\n"
    # A Jinja string literal that ends with the open thought: '<think>\n'
    # (a Qwen3.5+ generation prompt). Qwen3's writes only the empty one,
    # '<think>\n\n</think>\n\n', with thinking off.
    OPEN_THOUGHT_LITERAL = /<think>(?:\\n|\n)['"]/
    # Gemma 4's empty thought channel after the model cue, as its chat
    # template writes it with enable_thinking false (only where a model turn
    # starts: Prompt.prefill_for).
    GEMMA_EMPTY_THOUGHT = "<|channel>thought\n<channel|>"

    # What a native prompt gets for a level: the text before the system
    # prompt, the text after the assistant cue, and whether the level means
    # anything there (efforts have no native knob).
    Native = Data.define(:system_token, :prefill, :honoured)

    # efforts: the listed efforts, or nil when unknown; default_effort: the
    # model's default, or nil. mandatory says its list requires thinking.
    # why explains a mapping: :not_offered when listed efforts exclude the
    # choice, :unlisted when the list doesn't say, :failed when the last
    # list read failed.
    EffortAnswer = Data.define(:efforts, :why, :default_effort, :mandatory) do
      def initialize(efforts:, why:, default_effort: nil, mandatory: false) = super

      def self.from_model(info)
        efforts = info&.efforts
        new(efforts: efforts, why: efforts ? :not_offered : :unlisted,
            default_effort: info&.default_effort, mandatory: info&.thinking_mandatory || false)
      end
    end

    # The source a session's own level reads as.
    SESSION_SOURCE = "session"

    module_function

    # The nearest offered effort, ties upward; nil means the list doesn't
    # say, so use the common low/medium/high range. Off and default stay as is,
    # except that a mandatory-thinking model sends off at its lowest effort.
    def sent_level(level, efforts, mandatory: false)
      available = (efforts || %i[low medium high]).map(&:to_sym)
      if level == :off && mandatory
        return available.min_by { |candidate| EFFORTS.index(candidate) } || :low
      end
      return level unless EFFORTS.include?(level)
      return level if available.include?(level)

      index = EFFORTS.index(level)
      available.min_by { |candidate| [(EFFORTS.index(candidate) - index).abs, -EFFORTS.index(candidate)] }
    end

    # Whether a configured request field, or a cached template capability,
    # means this model's level doesn't determine the effort sent.
    def level_silent?(api:, sampling:, props: nil)
      return true if template_ignores_efforts?(props)

      case api&.to_sym
      when :openai
        sampling.key?(:reasoning_effort) || sampling.key?("reasoning_effort")
      when :anthropic
        # both-keys: config.yml's sampling has strings, a caller's may have symbols
        output = sampling[:output_config] || sampling["output_config"]
        return true if output.is_a?(Hash) && (output.key?(:effort) || output.key?("effort"))

        # both-keys: config.yml's sampling has strings, a caller's may have symbols
        thinking = sampling[:thinking] || sampling["thinking"]
        thinking.is_a?(Hash) && (thinking[:type] || thinking["type"]).to_s != "adaptive" # both-keys: as above
      else
        false
      end
    end

    # The supported levels and the fallback map a model can show; mandatory
    # models leave off out. No list is requested here: the answer is supplied
    # by the caller.
    def model_levels(effective, answer)
      return unless answer && %i[openai anthropic].include?(effective.entry&.api&.to_sym)

      efforts = answer.efforts && EFFORTS.select { |effort| answer.efforts.include?(effort) }
      available = efforts || %i[low medium high]
      levels = answer.mandatory ? available : [:off, *available]
      entry = { levels: levels.map(&:to_s) }
      entry[:always_thinks] = true if answer.mandatory
      silent = level_silent?(api: effective.entry.api, sampling: effective.sampling, props: cached_props(effective))
      if silent
        entry[:why] = answer.why.to_s if %i[unlisted failed].include?(answer.why)
        return entry
      end

      runs_at = EFFORTS.filter_map do |asked|
        next if available.include?(asked)

        [asked.to_s, sent_level(asked, available).to_s]
      end.to_h
      unless runs_at.empty?
        entry[:runs_at] = runs_at
        entry[:why] = answer.why.to_s
      end
      entry[:model_default] = answer.default_effort.to_s if answer.default_effort
      entry
    end

    # A session's own level from its file or a command word; nil for
    # anything else, default included (unset:
    # the session follows the process default and the model). Never warns:
    # a session file keeps a value it can't read as written.
    # @return [Symbol, nil]
    def session_level(value)
      return value if LEVELS.include?(value) && value != DEFAULT
      return nil unless value.is_a?(String)

      level = value.strip.downcase.to_sym
      LEVELS.include?(level) && level != DEFAULT ? level : nil
    end

    # A configured value as a level; nil when unset or not a level (that
    # warns once, naming +where+). YAML reads an unquoted `off` as false,
    # which is :off; true (`on`) isn't a level.
    # @return [Symbol, nil]
    def level(value, where)
      return nil if value.nil?
      return :off if value == false || value.to_s.strip.downcase == "false"

      text = value.to_s.strip.downcase
      return text.to_sym if LEVELS.include?(text.to_sym)

      hint = value == true || %w[true on].include?(text) ? "; `on` isn't one, `default` leaves it to the model" : ""
      ConfigFile.warn_once "Warning: #{where}: thinking must be one of #{LEVELS.join(", ")}#{hint}; ignored"
      nil
    end

    # The level for +lookup+'s model and where it came from ("session",
    # "--thinking", "models: qwen", "hosts.work", "thinking.level"; nil for
    # the default).
    # @param lookup [ModelLookup] the model's layers (EffectiveModel#lookup)
    # @param session [Symbol, nil] the session's own level (Session#thinking)
    # @return [Array(Symbol, String|nil)]
    def resolve(lookup, session: nil)
      return [session, SESSION_SOURCE] if session

      global, origin = global_level(lookup)
      return [global, origin == :cli ? "--thinking" : "SAMAGOTCHI_THINKING_LEVEL"] if global && %i[cli env].include?(origin)

      setting = lookup.model(:thinking)
      return [setting.value, "models: #{setting.key}"] if setting

      host = lookup.host(:thinking)
      return [host, "hosts.#{lookup.host_name}"] if host
      return [global, "thinking.level"] if global

      [DEFAULT, nil]
    end

    # #resolve, as a SettingExplained with the session's own level beside it.
    # @return [SettingExplained]
    def explain(lookup, session: nil)
      level, source = resolve(lookup, session: session)
      SettingExplained.new(level: level, source: source, own: session)
    end

    # thinking.level as a level and its origin (:cli, :env, :file), or nil.
    # @param lookup [ModelLookup] whose env the key is read with
    def global_level(lookup)
      raw, origin = lookup.global("thinking.level")
      return nil if origin == :default

      where = { cli: "--thinking", env: "SAMAGOTCHI_THINKING_LEVEL" }.fetch(origin, "thinking.level")
      value = level(raw, where)
      value ? [value, origin] : nil
    rescue StandardError
      nil
    end

    # What a level change costs the prompt cache on +target+ (/thinking's
    # note; CacheConfirm asks before the costly ones):
    #   :full      Gemma 4's prompt starts with <|think|> (the native
    #              profile, or a local chat server whose model name says
    #              gemma: its template writes the same token), so the whole
    #              prompt is read again;
    #   :provider  a remote chat host gets other request fields: Claude's
    #              message breakpoints and OpenAI's prefix cache are lost;
    #   :tail      native Qwen, a local chat server's Qwen and the rest:
    #              only the tail changes (llama.cpp and Splash keep the rest).
    # @param target [HostRegistry::ModelTarget]
    # @param profile [String, nil] the native prompt profile's name
    # @param inferred [String, nil] the profile a local chat host's model
    #   name says (ModelProfile.inferred_profile_name of its bare id)
    # @return [Symbol]
    def cache_cost(target, profile: nil, inferred: nil)
      entry = target.entry
      if entry&.chat?
        return :provider if entry.remote?

        return inferred == "gemma4" ? :full : :tail
      end

      profile == "gemma4" ? :full : :tail
    end

    # Request fields for an OpenAI-style chat host. off sends both switches
    # (the template's enable_thinking and the OpenAI-style reasoning_effort
    # "none"): llama.cpp, Splash and OpenRouter each honour one of them.
    # An effort goes as reasoning_effort (llama.cpp ignores it). default
    # sends nothing.
    # @return [Hash] frozen
    def chat_fields(level)
      case level
      when :off then { chat_template_kwargs: { enable_thinking: false }.freeze, reasoning_effort: "none" }.freeze
      when *EFFORTS then { reasoning_effort: level.to_s }.freeze
      else {}.freeze
      end
    end

    # Whether a chat host's /props (+props+, Client::ServerProps) says its
    # chat template takes no effort (llama.cpp's
    # chat_template_caps.supports_reasoning_effort: false), so +level+'s
    # reasoning_effort is ignored. false when it doesn't say.
    def effort_ignored?(level, props)
      EFFORTS.include?(level) && template_ignores_efforts?(props)
    end

    def template_ignores_efforts?(props)
      return false unless props&.answered? && props.body.is_a?(Hash)

      caps = props.body["chat_template_caps"]
      caps.is_a?(Hash) && caps["supports_reasoning_effort"] == false
    end

    def cached_props(effective)
      client = effective.client
      client.cached_server_props(model: effective.bare) if client.respond_to?(:cached_server_props)
    rescue StandardError
      nil
    end

    # Whether a llama.cpp /props answer (+props+, Client::ServerProps)
    # carries a chat template whose generation prompt opens a thought
    # (Qwen3.5 and later: `assistant\n` then '<think>\n' unless
    # enable_thinking is false). Read from the template's last
    # add_generation_prompt branch on: the message loop before it writes
    # earlier turns' thoughts. false when there is no template (a router's
    # own /props, an unloaded model, a failed probe).
    def opens_thought?(props)
      return false unless props.respond_to?(:answered?) && props.answered? && props.body.is_a?(Hash)

      template = props.body["chat_template"]
      return false unless template.is_a?(String)

      cue = template.rindex("add_generation_prompt")
      !cue.nil? && OPEN_THOUGHT_LITERAL.match?(template[cue..])
    end

    # The native prompt's switch for +level+ under +profile+.
    # @param profile [ModelProfile]
    # @param opens_thought [Boolean] the server's template opens a thought
    #   after the cue (#opens_thought?): qwen36 then gets the open thought
    #   at every level but off, as the template has it
    # @return [Native]
    def native(level, profile, opens_thought: false)
      off = level == :off
      honoured = !EFFORTS.include?(level)
      case profile&.name
      when "gemma4" then Native.new(system_token: off ? "" : GEMMA_THINK_TOKEN, prefill: off ? GEMMA_EMPTY_THOUGHT : "", honoured: honoured)
      when "qwen36"
        prefill = if off then QWEN_EMPTY_THOUGHT
                  elsif opens_thought then QWEN_OPEN_THOUGHT
                  else ""
                  end
        Native.new(system_token: "", prefill: prefill, honoured: honoured)
      else Native.new(system_token: "", prefill: "", honoured: level == DEFAULT)
      end
    end
  end
end
