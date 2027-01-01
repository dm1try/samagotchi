# frozen_string_literal: true

require_relative "config"
require_relative "host_address"
require_relative "log"
require_relative "background_thread"
require_relative "model_ref"
require_relative "client"
require_relative "model_list_store"
require_relative "served_lookup"
require_relative "served_ref"
require_relative "llm/adapters"
require_relative "llm/dialect"

module Samagotchi
  # HostRegistry manages multiple model hosts (llama.cpp, OpenAI-compatible, Anthropic) and
  # provides lazy model discovery aggregation.
  #
  # - Hosts are defined in config.yml `hosts:` section or synthesized from
  #   SAMAGOTCHI_SERVER_HOST/PORT env (via Config).
  # - Discovery is lazy: list_all_models is the explicit trigger (called by
  #   /models), not on startup. Each host's list is cached (60s, 10 minutes
  #   for a remote host) with skip-on-error; lists are LLM::ModelInfo.
  # - Routing: client_for_model resolves a (possibly qualified) model string
  #   to the appropriate Client instance: host:model, an alias, or an exact
  #   id in a cached list (default host first, then hosts: order); never by
  #   a substring.
  class HostRegistry
    CACHE_TTL_SECONDS = 60
    REMOTE_CACHE_TTL_SECONDS = 600
    # Seconds a remote host's stream may take to show something (a queued
    # free model on OpenRouter can send only keep-alives for minutes).
    REMOTE_FIRST_TOKEN_TIMEOUT = 120
    # Seconds a remote host's stream that showed something may go without
    # showing more (keep-alives alone can hold it until the read timeout).
    REMOTE_STREAM_IDLE_TIMEOUT = 120

    # One host's answer in list_all_models: the host it was listed from and
    # its port; models: the LLM::ModelInfo list it served ([] when it failed
    # or declared none); error: the listing failure text, nil when it answered.
    HostListing = Data.define(:host, :port, :models, :error) do
      def initialize(host: nil, port: nil, models: [], error: nil) = super
    end

    # url: the configured url, when the entry has one (host, port and scheme
    # come from it); api_key_env: the variable holding the host's API key;
    # auth: the header it goes in (LLM::ApiKey::SCHEMES), nil for the api's own default;
    # dialect: an api: anthropic host's LLM::Dialect name (#dialect_profile), nil when unset;
    # profile: the configured prompt profile name, if any;
    # first_token_timeout: the configured first-token limit (see #first_token_limit);
    # stream_idle_timeout: the configured stream-idle limit (see #stream_idle_limit);
    # vision: the configured true/false (VisionSupport), nil when unset;
    # sampling: the configured request parameters (SamplingSettings), nil when unset;
    # thinking: the configured level (Thinking), nil when unset;
    # reasoning_history: the configured level (ReasoningHistory), nil when unset;
    # remote: the configured true/false (#remote?), nil when unset;
    # window_tokens: the configured context window (ContextWindow.setting), nil when unset;
    # steer_cut_after: the seconds a cut waits for its thinking (SteerCutAfter), nil when unset;
    # llm_context_strategy: the configured layers (LLMContextStrategy), nil when unset;
    # llm_context_apply: the configured apply rule (LLMContextStrategy), nil when unset;
    # llm_context_budget_tokens: the configured context budget (LLMContextStrategy), nil when unset;
    # llm_context_cut: the configured cut (LLMContextStrategy), nil when unset;
    # control_tokens: the configured :escape or :keep (#control_tokens_mode), nil when unset;
    # models: the ids the host serves whatever it lists, {downcased id => HostModel} ({} when none).
    HostEntry = Struct.new(:name, :host, :port, :client, :api, :scheme, :url, :api_key_env, :auth, :dialect,
                           :profile, :first_token_timeout, :stream_idle_timeout, :vision, :sampling, :thinking, :reasoning_history, :remote,
                           :window_tokens, :steer_cut_after, :llm_context_strategy, :llm_context_apply, :llm_context_budget_tokens,
                           :llm_context_cut, :control_tokens, :models, keyword_init: true) do
      # Talks a chat API through an adapter (LLM::Adapters: the chat loop);
      # nil and raw apis use the raw-prompt loop.
      def chat? = LLM::Adapters.chat_api?(api)

      # The server root, e.g. for llama.cpp's own endpoints and recap.
      def root_url = "#{scheme || "http"}://#{host}:#{port}"

      # The OpenAI-compatible API base the chat loop talks to: the url as
      # configured, else the root's /v1.
      def openai_base_url = url || "#{root_url}/v1"

      # The API base the host's chat adapter talks to (LLM::Adapters): for
      # api: openai the OpenAI-compatible base; for api: anthropic the API
      # root without /v1 (as ANTHROPIC_BASE_URL; a url that ends in /v1
      # loses it, so requests never go to /v1/v1).
      def api_base_url
        return openai_base_url unless api&.to_sym == :anthropic

        LLM::AnthropicMessages.api_root(url || root_url)
      end

      # The header the host's key goes in: auth: when set, else the api's
      # own (for api: anthropic its dialect's, x-api-key unless the dialect
      # says otherwise; Bearer for every other api).
      def auth_scheme = auth || (api&.to_sym == :anthropic ? dialect_profile.auth : :bearer)

      # The LLM::Dialect an api: anthropic host's requests follow (STANDARD
      # when it names none).
      def dialect_profile = LLM::Dialect.for(dialect)

      # A provider on the network rather than a local server: hosts.<name>.remote
      # when set, else by its address (HostAddress.remote_address?). An API
      # key doesn't decide: a llama.cpp on the LAN can have one. A remote
      # host's model list is cached longer, it gets a first-token limit, and
      # it isn't asked for llama.cpp's /props.
      def remote? = remote.nil? ? HostAddress.remote_address?(scheme, host) : remote

      # What its OpenAI adapter does with control tokens in plain text
      # (LLM::ControlTokens): hosts.<name>.control_tokens when set, else
      # :keep for a remote host, :ask (LLM::LlamaServer) for a local one.
      def control_tokens_mode = control_tokens || (remote? ? :keep : :ask)

      def models_ttl = remote? ? REMOTE_CACHE_TTL_SECONDS : CACHE_TTL_SECONDS

      # Seconds a streamed answer may take to show something, or nil: the
      # host's first_token_timeout, else server.first_token_timeout, else
      # 120 for a remote host (a local server's long prompt eval is normal,
      # and read_timeout catches a dead one). 0 turns it off.
      def first_token_limit
        seconds = first_token_timeout
        seconds = HostAddress.configured_first_token_timeout if seconds.nil?
        seconds = remote? ? REMOTE_FIRST_TOKEN_TIMEOUT : nil if seconds.nil?
        seconds&.positive? ? seconds : nil
      end

      # Seconds a streamed answer that showed something may go without
      # showing more, or nil: the host's stream_idle_timeout, else
      # server.stream_idle_timeout, else 120 for a remote host (a local
      # server may buffer a long tool call's arguments, and read_timeout
      # catches a dead one). 0 turns it off.
      def stream_idle_limit
        seconds = stream_idle_timeout
        seconds = HostAddress.configured_stream_idle_timeout if seconds.nil?
        seconds = remote? ? REMOTE_STREAM_IDLE_TIMEOUT : nil if seconds.nil?
        seconds&.positive? ? seconds : nil
      end
    end

    # Where a model's requests go: the host entry, the client to use and the
    # model name to send (the host prefix stripped).
    ModelTarget = Data.define(:model, :entry, :bare_model, :client) do
      def root_url = entry.root_url
      def openai_base_url = entry.openai_base_url
    end

    # Raised when a client override is set on the shared registry (.current):
    # every command and chi web's routes would then send through it.
    class Shared < StandardError
      def initialize(msg = "HostRegistry.current is shared: set a client override on a registry of your own") = super
    end

    # A client that every target uses instead of its host's own (specs inject
    # a stub this way; the Engine/TUI `client:` keyword sets it).
    attr_reader :client_override

    # @raise [Shared] on the shared registry (.current)
    def client_override=(client)
      raise Shared if @shared

      @client_override = client
    end

    @current_mutex = Mutex.new

    # The registry this process's commands and chi web share: one per
    # process, built again when config.yml's hosts: no longer equal the ones
    # it was built from (HostConfig.all, compared as read: the YAML read is
    # mtime-cached), so a host added while chi web runs is listed on the next
    # read, and its model lists, index and adapters are kept while hosts:
    # stay. It doesn't rebuild on server.first_token_timeout,
    # server.stream_idle_timeout or the server.host/port fallback entry:
    # those are read at construction. It refuses a client override (Shared).
    # An Engine and the TerminalUI take it once, at their start: a running
    # worker keeps the hosts it started with, and takes in a host added to
    # config.yml since when a /model names it (#adopt, Engine#adopt_new_host!);
    # a changed host or a key only a new env variable has needs a restart.
    # For any env but the process ENV (chi self's spec envs): a fresh
    # registry on that env, never kept.
    # @return [HostRegistry]
    def self.current(env: ENV)
      return new(env: env) unless env.equal?(ENV)

      @current_mutex.synchronize do
        hosts = HostConfig.all
        if @current.nil? || hosts != @current_hosts
          @current = new(hosts_config: hosts, shared: true)
          @current_hosts = hosts
        end
        @current
      end
    end

    # Forget the shared registry (specs: one per example).
    def self.reset_current!
      @current_mutex.synchronize { @current = @current_hosts = nil }
    end

    # @param clock [#call, nil] monotonic seconds (specs)
    # @param shared [Boolean] .current's own: refuses a client override
    def initialize(hosts_config: nil, env: ENV, client_override: nil, clock: nil, shared: false)
      @client_override = client_override
      @shared = shared
      @env = env
      @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      @adapters = {}
      @host_lists = {}
      raw = hosts_config || HostConfig.all(env: env)
      @entries = {}
      raw.each do |key, cfg|
        entry = build_entry(key, cfg)
        @entries[entry.name] = entry
      end
      # Fallback single entry (should already be synthesized by hosts_config, but guard)
      if @entries.empty?
        host = Config.get("server.host")
        host = "localhost" if host.empty?
        port = Config.get("server.port").to_i
        port = 8080 if port <= 0
        @entries["default"] = HostEntry.new(name: "default", host: host, port: port, models: {},
                                            client: Client.new(host: host, port: port, name: "default"))
      end
      @mutex = Mutex.new
      @cache = nil
      @cache_at = nil
      @model_index = nil # downcased model_id => [host_name] in hosts: order
      # What each host serves now, for a `served` ref (ServedLookup).
      @served = ServedLookup.new(lister: ->(entry, **opts) { probe_models(entry, **opts) }, adapter: ->(entry) { listing_adapter(entry) },
                                 env: env, clock: @clock)
    end

    # The hosts by name. A NEW hash after #adopt: a caller that iterates one
    # keeps the one it got, and takes #entries again for the next call.
    attr_reader :entries

    # The env its hosts, aliases and saved lists are read with (ENV, or chi
    # self's): what an EffectiveModel's ModelLookup reads every layer with.
    attr_reader :env

    def default_entry
      @entries["default"] || @entries.values.first
    end

    def find_entry(name)
      @entries[name.to_s.strip.downcase]
    end

    # Takes in a host config.yml has now and this registry doesn't (one added
    # while its worker runs): built the way #initialize builds one, put in a
    # NEW hash (threads iterating #entries keep theirs), and the model index
    # and the list cache dropped (they were made without it). A host the
    # registry already has stays as it is, changed in config or not (a
    # changed host needs a restart; so does a key only a new env variable has).
    # @return [Boolean] whether a host was added
    def adopt(name)
      key = name.to_s.strip.downcase
      pair = HostConfig.all(env: @env).find { |host, _| host.to_s.downcase == key }
      return false unless pair

      @mutex.synchronize do
        return false if @entries.key?(key)

        @entries = @entries.merge(key => build_entry(*pair))
        @model_index = nil
        @cache = @cache_at = nil
      end
      true
    end

    # Parse host-qualified model string using known host names.
    # Returns [host_name_or_nil, bare_model]
    def parse_qualified_model(raw)
      ConfigFile.parse_host_qualified_model(raw, hosts: @entries)
    end

    # The names a models: entry may be under, in the order they are looked
    # up: +typed+ as given (maybe an alias), its alias's target, +resolved+
    # (what the model became, e.g. the default for a blank one), the part
    # after a host prefix, and the bare model the host is asked for.
    # Thinking, SamplingSettings, VisionSupport and ModelProfile all take these.
    # @param target [ModelTarget, nil] the resolved model's target (resolved when not given)
    # @return [Array<String>]
    # A served ref's own names (`served`, `main:served`) are left out: the
    # resolved id (the target's bare model) is what its models: entry is
    # under. An alias of main:served stays (its entry applies to any model).
    def lookup_names(typed, resolved: nil, target: nil, resolved_ref: nil)
      target ||= resolve(resolved || typed)
      ref = resolved_ref || model_ref(typed).ref
      [typed, ref, resolved, parse_qualified_model(typed).last, target.bare_model]
        .map { |name| name.to_s.strip }.reject(&:empty?)
        .reject { |name| ServedRef.literal?(name, hosts: @entries) }.uniq
    end

    # The host a model name, alias or host:model ref goes to and the model
    # id it is sent as (ModelRef: one alias pass). A ref that names a host
    # goes there. A bare id goes to the hosts whose cached list has it or
    # that declare it (hosts.<name>.models, known before any /models): the
    # default host when it is one of them, else the first in hosts: order.
    # When none does, the hosts whose saved list (ModelListStore, another
    # process's listing: a worker spawned with --model never lists) has
    # it, the same way; else the default host (no discovery here, the
    # latency budget). Never by a substring.
    #
    # A served ref (ServedRef: main:served; a bare one is the default
    # host's) goes to its host with +served_id+ when given (a turn's pin),
    # else the id ServedLookup#cached knows, else the word itself: never a
    # request, never a raise.
    def host_for_model(raw_model, served_id: nil)
      ref = raw_model.is_a?(ModelRef) ? raw_model : model_ref(raw_model)
      return served_target(ref, served_id) if ServedRef.served?(ref)
      # ModelRef names a host only when it is one of ours
      return [find_entry(ref.host_name), ref.id] if ref.host_name

      candidates = hosts_with_model(ref.id)
      default = default_entry
      name = candidates.include?(default.name) ? default.name : candidates.first
      [(name && find_entry(name)) || default, ref.id]
    end

    # The hosts that list or declare the model id +id+, in hosts: order: by
    # the cached lists and hosts.<name>.models, else by the saved lists
    # (ModelListStore). None asked: no discovery here.
    # @return [Array<String>] host names, empty when no host has it
    def hosts_with_model(id)
      down = id.to_s.strip.downcase
      listed = @mutex.synchronize { @model_index }&.fetch(down, nil) || []
      names = @entries.values.select { |e| listed.include?(e.name) || e.models&.key?(down) }.map(&:name)
      names.empty? ? saved_hosts_for(down) : names
    end

    # The chat adapter for a host (one per host, so its cached model list
    # serves the context window), as LLM::Adapters builds it for the host's
    # api. Only chat hosts use it for turns.
    # @return [LLM::OpenAIChat]
    def adapter_for(entry)
      @mutex.synchronize do
        @adapters[entry.name] ||= LLM::Adapters.for(entry, models_ttl: entry.models_ttl,
                                                           first_token_timeout: entry.first_token_limit,
                                                           stream_idle_timeout: entry.stream_idle_limit)
      end
    end

    # A host's models as ModelInfo: a chat host's from its adapter, a raw
    # host's from its Client (ids from the server's own list shape).
    def list_models_for(entry)
      return adapter_for(entry).list_models if entry.chat? && !@client_override

      raw_infos(client_for(entry).list_models)
    end

    # List one host's models and save them to ModelListStore: what
    # ModelProfile.model_warning re-lists on a miss (a fresh saved list that
    # lacks the id: the server may have been reloaded with another model),
    # so the saved list catches up at spawn time. Only that host is asked,
    # and never through the cache (a fresh listing is the point).
    # @param name [String, Symbol, nil] a host name; anything else lists
    #   nothing
    # @return [Array<String>, nil] the ids the host lists now, nil for an
    #   unknown name or when the host fails to list (nothing is saved then:
    #   a host that is down keeps the ids we know)
    def list_models(name)
      entry = name.nil? ? nil : find_entry(name)
      return nil unless entry

      save_model_list(entry.name, list_models_for(entry))&.ids
    rescue StandardError => e
      Log.warn(:model, "list_failed", host: name.to_s, error: e.class.name, msg: e.message.to_s[0, 500])
      nil
    end

    def client_for_model(raw_model)
      host_entry, bare = host_for_model(raw_model)
      [client_for(host_entry), bare, host_entry]
    end

    # The single host/model resolution: the alias applied, the host and
    # the name sent to the server (host_for_model).
    # @param raw_model [String] a model name, alias or host:model ref
    # @return [ModelTarget]
    # @param served_id [String, nil] a served ref's id as the turn pinned it
    #   (ignored for any other ref)
    def resolve(raw_model, served_id: nil)
      entry, bare = host_for_model(raw_model, served_id: served_id)
      model = raw_model.is_a?(ModelRef) ? raw_model.typed : raw_model
      ModelTarget.new(model: model, entry: entry, bare_model: bare, client: client_for(entry))
    end

    # The host entry a served ref goes to: its own host, else the default
    # one (a bare `served`, or +host+: a hosts: name a side setting gives).
    # @return [HostEntry]
    def served_entry(raw, host: nil)
      ref = raw.is_a?(ModelRef) ? raw : model_ref(raw)
      (ref.host_name && find_entry(ref.host_name)) || (host && find_entry(host)) || default_entry
    end

    # Whether +raw+ is a served ref (ServedRef.served?, the alias applied).
    def served?(raw) = ServedRef.served?(model_ref(raw))

    # A served ref's id with no request (ServedLookup#cached), nil when
    # nothing is known or +raw+ isn't one.
    # @return [String, nil]
    def cached_served_id(raw, host: nil)
      ref = model_ref(raw)
      ServedRef.served?(ref) ? @served.cached(served_entry(ref, host: host)) : nil
    end

    # Lists a served ref's host unless it was listed less than +max_age+
    # seconds ago (ServedLookup#refresh!; bounded, no retry).
    # +timeout+ (seconds) caps the listing's timeouts (System 1's deadline);
    # +cancel_controller+ cuts it (a judgment's Stop).
    # @return [ServedLookup::Resolution, nil] nil when +raw+ isn't a served ref
    def refresh_served!(raw, max_age: 0, host: nil, timeout: nil, cancel_controller: nil)
      ref = model_ref(raw)
      return nil unless ServedRef.served?(ref)

      @served.refresh!(served_entry(ref, host: host), max_age: max_age, timeout: timeout, cancel_controller: cancel_controller)
    end

    # Why a served ref can't run, as this registry's last listing of its host
    # said (none or several models; ServedLookup#cached_refusal), with no
    # request; nil when it can, nothing was listed yet, or +raw+ isn't one.
    # @return [String, nil]
    def cached_served_refusal(raw, host: nil)
      ref = model_ref(raw)
      ServedRef.served?(ref) ? @served.cached_refusal(served_entry(ref, host: host)) : nil
    end

    # Forget a served ref's listing (the next turn's start lists again).
    def invalidate_served!(raw, host: nil)
      ref = model_ref(raw)
      @served.invalidate!(served_entry(ref, host: host)) if ServedRef.served?(ref)
    end

    # The models +entry+'s host lists now, as one bounded request: a probe
    # adapter (short timeouts, no retry, as SelfReport's) on a chat host, the
    # Client's #list_models_probe on a native one. Never the turn adapter's
    # list (its retries and turn timeouts). A Stop cuts it (the thread's
    # Client.probe_cancel: a turn's controller). Raises on failure.
    # +timeout+ (seconds) lowers the chat probe's timeouts; +cancel_controller+
    # (a judgment's) cuts it instead of the thread's.
    # @return [Array<LLM::ModelInfo>]
    def probe_models(entry, timeout: nil, cancel_controller: nil)
      if entry.chat? && !@client_override
        return LLM::Adapters.for(entry, open_timeout: [Client::CONTEXT_WINDOW_PROBE_OPEN_TIMEOUT, timeout].compact.min,
                                        timeout: [Client::CONTEXT_WINDOW_PROBE_READ_TIMEOUT, timeout].compact.min, retries: false,
                                        env: @env).list_models(cancel_controller: cancel_controller || Client.probe_cancel)
      end

      client = client_for(entry)
      raw_infos(client.respond_to?(:list_models_probe) ? client.list_models_probe : client.list_models)
    end

    # What the alias +raw_model+ became, for an error that names only the
    # host ("splash is an alias: gemma-x on host main"), or nil when it
    # isn't an alias. An alias without a host of its own goes where a bare
    # id goes (#host_for_model), often the default host the user never typed.
    # @return [String, nil]
    def alias_note(raw_model)
      ref = model_ref(raw_model)
      return nil unless ref.alias_name

      target = resolve(raw_model)
      "#{ref.alias_name} is an alias: #{target.bare_model} on host #{target.entry.name}"
    end

    # The model id a host is sent for +raw+ (and what readers that name the
    # model compare or key by: the wire, the guardrails' models: rules, the
    # memory overlay key, the served-model mismatch, a side target): its
    # alias applied, a known host prefix stripped ("box:gemma" → "gemma").
    # The one source of that id, read from the parsed ref only: no resolve,
    # no model index or saved list, never a request, so it answers when a
    # resolve breaks. Equal to resolve(raw).bare_model.
    # @param raw [String] a model name, alias or host:model ref
    # @return [String]
    #
    # A served ref's id is +served_id+ (a turn's pin) when given, else the
    # one ServedLookup#cached knows (on its host, or +host+'s for a bare
    # one), else the word `served`.
    # @return [String]
    def sent_model_id(raw, served_id: nil, host: nil)
      ref = model_ref(raw)
      return ref.id unless ServedRef.served?(ref)

      served_id || @served.cached(served_entry(ref, host: host)) || ref.id
    end
    alias bare_name sent_model_id

    # The ref a turn's generations are counted under (SessionMetrics'
    # per-model segments, the switch check) for +raw+: the stored ref
    # (ModelRef#ref), or for a served ref the host and the id it resolves to
    # ("main:q8"; the stored ref while nothing is known). Like
    # #sent_model_id, never resolving. See EffectiveModel#turn_ref, its value
    # on a resolved model.
    # @return [String]
    def turn_ref(raw, served_id: nil)
      ref = model_ref(raw)
      return ref.ref unless ServedRef.served?(ref)

      id = served_id || @served.cached(served_entry(ref))
      id ? "#{served_entry(ref).name}:#{id}" : ref.ref
    end

    # +raw+ parsed against these hosts and config.yml's aliases.
    # @return [ModelRef]
    def model_ref(raw)
      aliases = begin
        ConfigFile.model_aliases(env: @env)
      rescue StandardError
        {}
      end
      ModelRef.parse(raw, hosts: @entries, aliases: aliases)
    end

    def client_for(entry)
      @client_override || entry.client
    end

    # List models on all hosts in parallel. On error per-host, skip with error entry (no failover).
    # Returns { host_name => HostListing }
    # Also populates the model index. Unless forced, a host's list is reused
    # for its TTL (60s; 10 minutes for a remote host).
    #
    # With +wait+ (seconds), answers by one shared deadline: a host still
    # listing then gets the error "no answer in S s" and its thread is left
    # running (only for a short-lived process: `chi models`). Such a partial
    # listing is not stored as the cache or the model index, so a later
    # resolve doesn't miss the slow host's ids; finished hosts' lists are
    # kept for their TTL as usual.
    def list_all_models(force: true, wait: nil)
      results = {}
      results_mutex = Mutex.new
      threads = @entries.map do |name, entry|
        fresh = !force && fresh_list(name, entry)
        next results_mutex.synchronize { results[name] = fresh } if fresh

        BackgroundThread.start("model-list:#{name}", area: :model, kind: :one_shot) do
          begin
            models = list_models_for(entry)
            data = HostListing.new(host: entry.host, port: entry.port, models: models, error: nil)
            @mutex.synchronize { @host_lists[name] = { data: data, at: @clock.call } }
            save_model_list(name, models)
          rescue StandardError => e
            Log.warn(:model, "list_failed", host: name, error: e.class.name, msg: e.message.to_s[0, 500])
            data = HostListing.new(host: entry.host, port: entry.port, models: [], error: list_error(e))
          end
          results_mutex.synchronize { results[name] = data }
        end
      end
      if wait
        deadline = @clock.call + wait
        threads.each { |thread| thread.join([deadline - @clock.call, 0].max) if thread.is_a?(Thread) }
        partial = false
        # a new hash: the threads keep writing into +results+ (their closure's)
        snapshot = results_mutex.synchronize do
          @entries.each_with_object({}) do |(name, entry), acc|
            acc[name] = results.fetch(name) do
              partial = true
              HostListing.new(host: entry.host, port: entry.port, models: [],
                              error: "no answer in #{wait == wait.to_i ? wait.to_i : wait} s")
            end
          end
        end
        return snapshot if partial
      else
        threads.each { |thread| thread.join if thread.is_a?(Thread) }
      end

      # Model index: model_id downcased -> the hosts listing it, in hosts:
      # order (not the order the threads answered in).
      index = Hash.new { |h, k| h[k] = [] }
      @entries.each_key do |hname|
        data = results[hname]
        next if data.nil? || data.error

        Array(data.models).each do |m|
          down = m.id.to_s.strip.downcase
          index[down] << hname unless down.empty? || index[down].include?(hname)
        end
      end
      index.default_proc = nil

      @mutex.synchronize do
        @cache = results
        @cache_at = @clock.call
        @model_index = index
      end
      results
    end

    def cached_results
      @mutex.synchronize { @cache }
    end

    # Hosts, their addresses, key variable names and declared models, never
    # the environment: it holds every host's API key (a failing spec prints
    # the registry).
    def inspect
      hosts = @entries.values.map do |entry|
        parts = [entry.api_base_url]
        parts << "key=#{entry.api_key_env}" if entry.api_key_env
        parts << "models=#{entry.models.values.map(&:id).join(",")}" unless entry.models.empty?
        "#{entry.name}(#{parts.join(" ")})"
      end
      "#<#{self.class.name} #{hosts.join(", ")}>"
    end

    def pretty_print(printer) = printer.text(inspect)

    private

    # One host's entry and its client, from its config.yml form.
    def build_entry(key, cfg)
      cfg = HostConfig.coerce(key, cfg)
      # Every HostConfig field is a HostEntry member (a new one must be added there too).
      fields = cfg.to_h.merge(name: key.to_s.downcase, port: cfg.port.to_i, api: cfg.api&.to_sym, models: cfg.models || {})
      entry = HostEntry.new(**fields)
      entry.client = Client.new(host: cfg.host, port: cfg.port, scheme: cfg.scheme,
                                first_token_timeout: entry.first_token_limit,
                                stream_idle_timeout: entry.stream_idle_limit, name: entry.name,
                                api_key_env: entry.api_key_env, auth: entry.auth_scheme, env: @env)
      entry
    end

    # A listing error as text without the host's name (a provider error's
    # #detail: "connection refused", "request failed after …"): every line
    # that shows it names the host itself.
    def list_error(error) = error.is_a?(LLM::ProviderError) ? error.detail : error.message

    # A raw server list (Client#list_models: the server's own shape) as ModelInfo.
    def raw_infos(list)
      Array(list).map do |raw|
        if raw.is_a?(Hash)
          id = raw["id"] || raw["model"] || raw["name"]
          LLM::ModelInfo.new(id: id.to_s, context_window: nil, supports_tools: nil, raw: raw)
        else
          LLM::ModelInfo.new(id: raw.to_s, context_window: nil, supports_tools: nil, raw: {})
        end
      end
    end

    # [entry, id] for a served +ref+ (#host_for_model).
    def served_target(ref, served_id)
      entry = served_entry(ref)
      [entry, served_id || @served.cached(entry) || ref.id]
    end

    # A chat host's turn adapter, whose cached list the served lookup reads
    # and primes; nil on a native host or under a client override.
    def listing_adapter(entry)
      entry.chat? && !@client_override ? adapter_for(entry) : nil
    end

    # Save a host's just-listed models on disk, for the processes that spawn
    # a worker without listing (`chi send --new --model`, delegate):
    # ModelListStore is what they check an id against.
    def save_model_list(name, models)
      ModelListStore.save(name, Array(models).map(&:id), env: @env)
    end

    # The configured hosts, in hosts: order, whose fresh saved list
    # (ModelListStore) has +down+ (a downcased id). The store never raises.
    def saved_hosts_for(down)
      saved = ModelListStore.read(env: @env)
      @entries.each_key.select do |name|
        list = saved[name]
        list && !list.stale? && list.known?(down)
      end
    end

    def fresh_list(name, entry)
      @mutex.synchronize do
        cached = @host_lists[name]
        cached[:data] if cached && (@clock.call - cached[:at]) < entry.models_ttl
      end
    end
  end
end
