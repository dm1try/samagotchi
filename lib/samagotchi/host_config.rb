# frozen_string_literal: true

require "uri"
require_relative "config"
require_relative "host_model"
require_relative "llm_context_strategy"
require_relative "llm/dialect"
require_relative "reasoning_history"

module Samagotchi
  # One config.yml hosts: entry, parsed and checked (HostConfig.all
  # holds them by lowercased name; HostRegistry builds its HostEntry from
  # one).
  #
  # name: the lowercased entry name; host, port, scheme: where it is (from
  # url: when given); url: the configured url, nil when host/port; api: a
  # symbol, nil when unset (llama_cpp's raw-prompt loop); auth: the header the API key goes in
  # (LLM::ApiKey::SCHEMES), nil when unset; dialect: an api: anthropic
  # host's LLM::Dialect name, nil when unset; control_tokens: :escape or
  # :keep, nil when unset (HostEntry#control_tokens_mode); the rest as
  # HostRegistry::HostEntry describes them, nil when unset; models:
  # {downcased id => HostModel}.
  HostConfig = Data.define(:name, :host, :port, :scheme, :url, :api, :api_key_env, :auth, :dialect, :profile,
                           :first_token_timeout, :stream_idle_timeout, :vision, :sampling, :thinking, :reasoning_history, :remote,
                           :window_tokens, :steer_cut_after, :llm_context_strategy, :llm_context_apply, :llm_context_budget_tokens,
                           :llm_context_cut, :control_tokens, :models) do
    # Every field but name may be left out: nil, models {}.
    def initialize(**fields)
      super(**members.to_h { |m| [m, nil] }, models: {}, **fields)
    end

    # config.yml's hosts: by lowercased name; an entry that is disabled or
    # invalid (warned) is left out. No entry left: "default", from
    # server.host/port.
    # @return [Hash{String => HostConfig}]
    def self.all(env: ENV, path: ConfigFile.global_path(env: env))
      data = ConfigFile.read_yaml(env: env, path: path)
      raw_hosts = data[ConfigFile::HOSTS_KEY] if data.is_a?(Hash)

      normalized = {}
      if raw_hosts.is_a?(Hash)
        raw_hosts.each do |raw_name, raw_cfg|
          host = parse(raw_name, raw_cfg)
          normalized[host.name] = host if host
        end
        warn_duplicate_models(normalized)
      end
      normalized["default"] = default_host(data, env) if normalized.empty?
      normalized
    rescue StandardError => e
      Log.error(:config, "hosts_config_failed", error: e.class.name, message: e.message)
      {}
    end

    # The names (lowercased) of the hosts entries with enabled: false, which
    # .all leaves out, from config.yml's hosts:.
    # @return [Array<String>]
    def self.disabled_names(env: ENV, path: ConfigFile.global_path(env: env))
      data = ConfigFile.read_yaml(env: env, path: path)
      raw = data[ConfigFile::HOSTS_KEY] if data.is_a?(Hash)
      return [] unless raw.is_a?(Hash)

      raw.filter_map { |name, cfg| name.to_s.strip.downcase if cfg.is_a?(Hash) && disabled?(cfg) }
    rescue StandardError # degrade-ok: Config↔Log: Log resolves its file and level through Config
      []
    end

    # Whether config.yml's hosts: has an entry +name+; the "default" host
    # made from server.host/port has none.
    def self.written?(name, env: ENV, path: ConfigFile.global_path(env: env))
      data = ConfigFile.read_yaml(env: env, path: path)
      raw = data[ConfigFile::HOSTS_KEY] if data.is_a?(Hash)
      raw.is_a?(Hash) && raw.any? { |key, _| key.to_s.strip.casecmp?(name.to_s) }
    end

    # +raw+ parsed against config.yml's hosts (or +hosts+) and aliases.
    # @return [ModelRef]
    def self.model_ref(raw, env: ENV, path: ConfigFile.global_path(env: env), hosts: nil)
      ModelRef.parse(raw, hosts: hosts || all(env: env, path: path), aliases: ConfigFile.model_aliases(env: env, path: path))
    end

    # The host chi uses when hosts: names none: server.host/port.
    def self.default_host(data, env)
      opts = { file_data: data, env: env, cli_overrides: Config.cli_overrides }
      host = Config.resolve("server.host", **opts).to_s.strip
      host = "localhost" if host.empty?
      port = Config.resolve("server.port", **opts).to_i
      port = 8080 if port <= 0 || port > 65_535
      new(name: "default", host: host, port: port)
    end
    private_class_method :default_host

    # Two hosts declaring one id under hosts.<name>.models: a bare id goes
    # where HostRegistry#host_for_model sends it (the default host when it
    # declares the id, else the first in hosts: order); say so once.
    def self.warn_duplicate_models(hosts)
      declared = Hash.new { |h, k| h[k] = [] }
      hosts.each { |name, cfg| cfg.models.each { |down, model| declared[down] << [name, model.id] } }
      declared.each_value do |owners|
        next if owners.size < 2

        names = owners.map(&:first)
        id = owners.first.last
        goes = names.include?("default") ? "default" : "#{names.first} unless the default host lists it"
        ConfigFile.warn_once "Warning: #{names.map { |n| "hosts.#{n}.models" }.join(" and ")} #{names.size == 2 ? "both" : "all"} " \
                             "declare #{id}; a bare #{id} goes to #{goes}"
      end
    end
    private_class_method :warn_duplicate_models

    # A hosts: entry as written in config.yml,
    # or nil when it is disabled (enabled: false) or invalid. An invalid
    # one warns once, naming the entry, the way each reader of a setting
    # does for a bad value (that value is then unset).
    # @param raw_name [String, Symbol]
    # @param raw [Hash] string or symbol keys
    # @return [HostConfig, nil]
    def self.parse(raw_name, raw)
      name = raw_name.to_s.strip
      return nil if name.empty?
      return invalid(name, "must match /[a-z0-9][a-z0-9._-]*/i") unless name.match?(ConfigFile::HOST_NAME_RE)
      return invalid(name, "expected mapping") unless raw.is_a?(Hash)
      return nil if disabled?(raw)

      value = ->(key) { raw.key?(key.to_s) ? raw[key.to_s] : raw[key.to_sym] }
      where = "hosts entry '#{name}'"
      fields = {
        api_key_env: value.call(:api_key_env).to_s.strip.then { |v| v.empty? ? nil : v },
        # Kept as written; ModelProfile.resolve warns about an unknown one.
        profile: value.call(:profile).to_s.strip.downcase.then { |v| v.empty? ? nil : v },
        first_token_timeout: value.call(:first_token_timeout),
        stream_idle_timeout: value.call(:stream_idle_timeout),
        vision: ConfigFile.vision_flag(value.call(:vision), where),
        remote: ConfigFile.bool_flag(value.call(:remote), where, "remote"),
        window_tokens: ConfigFile.window_tokens(value.call(:window_tokens), where),
        steer_cut_after: SteerCutAfter.seconds(value.call(:steer_cut_after), where),
        sampling: ConfigFile.sampling_map(value.call(:sampling), where),
        thinking: Thinking.level(value.call(:thinking), where),
        reasoning_history: ReasoningHistory.level(value.call(:reasoning_history), where),
        llm_context_strategy: LLMContextStrategy.parse(value.call(LLMContextStrategy::KEY), where),
        llm_context_apply: LLMContextStrategy.parse_apply(value.call(LLMContextStrategy::APPLY_KEY), where),
        models: HostModel.parse_map(value.call(:models), name),
        llm_context_budget_tokens: LLMContextStrategy.parse_budget(value.call(LLMContextStrategy::BUDGET_KEY), where),
        llm_context_cut: LLMContextStrategy.parse_cut(value.call(LLMContextStrategy::CUT_KEY), where)
      }
      %i[first_token_timeout stream_idle_timeout].each do |key|
        timeout = fields[key]
        next if timeout.nil? || (timeout.is_a?(Numeric) && !timeout.negative?)

        ConfigFile.warn_once "Warning: #{where}: #{key} must be seconds (0 = off); using the default"
        fields[key] = nil
      end
      api_key_env = fields[:api_key_env]
      unless api_key_env.nil? || api_key_env.match?(ConfigFile::ENV_NAME_RE)
        return invalid(name, "api_key_env must be an environment variable name")
      end

      auth = value.call(:auth).to_s.strip.downcase
      fields[:auth] = HostConfig::AUTH_SCHEMES[auth] unless auth.empty?
      return invalid(name, "auth must be one of #{HostConfig::AUTH_SCHEMES.keys.join(", ")}") if !auth.empty? && fields[:auth].nil?

      if fields[:auth] && fields[:api_key_env].nil?
        ConfigFile.warn_once "Warning: #{where}: auth has no effect without api_key_env (no key is sent)"
      end

      kind = parse_api(name, value.call(:api), value.call(:transport)) or return nil
      location = parse_location(name, value, api: kind[:api]) or return nil
      fields[:dialect] = LLM::Dialect.parse(value.call(:dialect), where, api: kind[:api])
      fields[:control_tokens] = parse_control_tokens(value.call(:control_tokens), where, api: kind[:api])
      new(name: name.downcase, **location, **kind, **fields)
    rescue StandardError => e
      # One entry that trips a reader is dropped on its own, and said so;
      # the other hosts stay (the worker's copy too).
      invalid(name || raw_name, "#{e.class}: #{e.message}")
    end

    # A literal Hash of fields (specs and in-memory callers building a
    # HostRegistry) as a HostConfig, unchecked; a HostConfig as it is.
    # @param name [String] the entry's name
    # @param cfg [HostConfig, Hash] symbol keys, as #to_h gives them
    def self.coerce(name, cfg)
      return cfg if cfg.is_a?(HostConfig)

      new(**cfg.to_h.slice(*members), name: name.to_s.downcase)
    end

    # enabled: false (or "false", any case) in a hosts entry as written.
    def self.disabled?(raw)
      enabled = if raw.key?("enabled")
                  raw["enabled"]
                else
                  (raw.key?(:enabled) ? raw[:enabled] : true)
                end
      enabled == false || enabled.to_s.strip.downcase == "false"
    end

    # host/port/scheme/url from url:, or from host: and port:; nil (warned)
    # when they are wrong. An api: anthropic entry with neither has
    # ANTHROPIC_URL.
    def self.parse_location(name, value, api: nil)
      host = value.call(:host)
      port = value.call(:port)
      url = value.call(:url).to_s.strip
      url = HostConfig::ANTHROPIC_URL if url.empty? && api == :anthropic && host.to_s.strip.empty? && port.to_s.strip.empty?
      scheme = "http"
      unless url.empty?
        return invalid(name, "give url or host/port, not both") unless host.to_s.strip.empty? && port.to_s.strip.empty?

        uri = begin
          URI.parse(url)
        rescue URI::InvalidURIError
          nil
        end
        return invalid(name, "url must be an http(s) URL") unless uri.is_a?(URI::HTTP) && !uri.host.to_s.empty?

        host = uri.host
        port = uri.port
        scheme = uri.scheme
        url = url.chomp("/")
      end
      host = host.to_s.strip
      return invalid(name, "host is required") if host.empty?

      port = port.to_s.strip.empty? ? 8080 : port.to_i
      return invalid(name, "invalid port") if port <= 0 || port > 65_535

      { host: host, port: port, scheme: scheme, url: url.empty? ? nil : url }
    end
    private_class_method :parse_location

    # { api: } (a symbol, nil when not given), or nil (warned) when the api
    # is unknown. A removed api (RemovedApi) in api: or in the old
    # transport: key leaves the entry out with its line; any other
    # transport: is only warned about at start
    # (ConfigFile.removed_transport_problem).
    def self.parse_api(name, api, transport)
      %w[api transport].zip([api, transport]).each do |key, written|
        return invalid(name, ConfigFile::RemovedApi.new("hosts.#{name}.#{key}", written.to_s.strip).message) if ConfigFile.removed_api?(written)
      end
      api = api.to_s.strip.downcase
      return { api: nil } if api.empty?
      return invalid(name, "unknown api '#{api}'") unless ConfigFile::VALID_APIS_FOR_CONFIG.include?(api)

      { api: api.to_sym }
    end
    private_class_method :parse_api

    # control_tokens: as written; an unknown value warns once and is ignored,
    # and so is one on api: anthropic, whose adapter writes its own body.
    # @return [Symbol, nil]
    def self.parse_control_tokens(value, where, api:)
      text = value.to_s.strip.downcase
      return nil if text.empty?

      problem = if !HostConfig::CONTROL_TOKENS.include?(text) then "must be one of #{HostConfig::CONTROL_TOKENS.join(", ")}"
                elsif api == :anthropic then "has no effect on api: anthropic"
                end
      return text.to_sym unless problem

      ConfigFile.warn_once "Warning: #{where}: control_tokens #{problem}; ignored"
      nil
    end
    private_class_method :parse_control_tokens

    def self.invalid(name, reason)
      ConfigFile.warn_once "Warning: ignoring hosts entry '#{name}': #{reason}"
      nil
    end
    private_class_method :invalid
  end

  # An api: anthropic host without url/host talks to Anthropic's own API.
  HostConfig::ANTHROPIC_URL = "https://api.anthropic.com"
  # control_tokens: as written.
  HostConfig::CONTROL_TOKENS = %w[escape keep].freeze
  # auth: as written => the LLM::ApiKey scheme.
  HostConfig::AUTH_SCHEMES = { "bearer" => :bearer, "x-api-key" => :x_api_key }.freeze
end
