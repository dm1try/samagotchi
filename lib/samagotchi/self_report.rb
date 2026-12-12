# frozen_string_literal: true

require_relative "version"
require_relative "config"
require_relative "context_window"
require_relative "degrade"
require_relative "effective_model"
require_relative "session"
require_relative "log_path"
require_relative "model_profile"
require_relative "model_overlay"
require_relative "model_notes"
require_relative "prompt_note"
require_relative "thinking"
require_relative "reasoning_history"
require_relative "served_model"
require_relative "host_registry"
require_relative "host_keys"
require_relative "llm/adapters"
require_relative "tools/memory"
require_relative "hooks/loader"
require_relative "installed_bundles"
require_relative "bundle_manifest"
require_relative "memory_bundle/system_bundle"
require_relative "memory_index/size"
require_relative "memory_index/entry_size"
require_relative "desktop"
require_relative "live_versions"
require_relative "web/lan"
require_relative "web/running"
require_relative "chi_home"
require_relative "home_notice"
require_relative "project_env"
require_relative "self_report/plugins"

module Samagotchi
  # `chi self`: where this chi lives and what it is configured to use.
  #
  # Read-only and nearly offline (one short /props GET for the served model,
  # nothing else asks a model server; /api/info GETs for this machine's
  # chi web), so the agent can run it via `execute`
  # to orient itself — source dir to rg, config path, memory dirs, sessions,
  # model/host, bundle versions — without guessing from $PATH.
  module SelfReport
    SOURCE_DIR = File.expand_path("../..", __dir__)

    module_function

    def text(env: ENV)
      rows = fields(env: env)
      width = rows.map { |label, _| label.length }.max
      rows.map { |label, value| "#{label.ljust(width)}  #{value}" }.join("\n")
    end

    def fields(env: ENV)
      default = model_name
      model = session_model(env) || default
      [
        ["version", "#{VERSION} (ruby #{RUBY_VERSION})"],
        ["source", "#{SOURCE_DIR} (#{install_kind})"],
        ["home", home_summary(env)],
        ["project env", project_env_summary(env)],
        ["config", with_presence(ConfigFile.global_path(env: env))],
        ["hooks dir", hooks_dir(env)],
        ["memories", Tools::MemoryRead.memories_dir("system", env: env)],
        ["project memories", Tools::MemoryRead.memories_dir("project", env: env)],
        ["memory index", memory_index_summary(env)],
        ["big memories", big_memories_summary(env)],
        ["sessions", Session.default_state_dir(env: env)],
        ["log", log_path(env)],
        ["model", model ? model_label(model, default, env) : "(not configured)"],
        ["model key", model ? model_key_for(model, env) : "-"],
        ["model notes", model ? model_notes_for(model, env) : "-"],
        ["host", model ? host_for(model, env) : "-"],
        ["api key", model ? api_key_for(model, env) : "-"],
        ["loop", model ? loop_for(model, env) : "-"],
        ["profile", model ? profile_for(model, env) : "-"],
        ["thinking", model ? thinking_for(model, env) : "-"],
        ["reasoning history", model ? reasoning_history_for(model, env) : "-"],
        ["served model", model ? served_model_for(model, env) : "-"],
        ["context window", context_window(env, model)],
        ["bundles", bundles_summary],
        *plugins_row(env),
        ["desktop", desktop_summary(env)],
        ["chi web", web_summary(env)]
      ]
    end

    WEB_TIMEOUT = 0.3

    # Whether a chi web answers on this machine (LiveVersions.web_answering:
    # the port it recorded, else config's), and whether a phone can reach it
    # (LAN mode: /api/info's lan).
    def web_summary(env = ENV)
      configured = LiveVersions.configured_web_port
      answer = LiveVersions.web_answering(Web::Lan.local_host(Config.get("web.host")), configured,
                                          path: Web::Running.path(env: env), timeout: WEB_TIMEOUT)
      return "not running on port #{configured}" unless answer
      return "LAN on #{answer.info["lan"]}:#{answer.port} (and 127.0.0.1)" if answer.info["lan"]

      "on 127.0.0.1:#{answer.port} (this machine only)"
    end

    # "git checkout" when running from a repo (bin/chi), "installed gem" when
    # under a gem path; the installed gem's files are not meant to be edited.
    def install_kind(dir = SOURCE_DIR)
      return "git checkout" if File.exist?(File.join(dir, ".git"))
      return "installed gem" if Gem.path.any? { |p| dir.start_with?(File.join(p, "gems") + File::SEPARATOR) }

      "directory"
    end

    # The debug log every chi process appends to (LogPath): the sessions
    # dir's sibling by default, so a chi that wants to read its own trail
    # doesn't guess ~/.local/state.
    def log_path(env)
      LogPath.resolve(env: env) || "(disabled: log.disable)"
    end

    # "system ~2.0k tokens (54 lines), project ~1.4k tokens (35 lines)":
    # the two indexes every prompt carries (before a session's mutes), a
    # scope over memory.index_warn_tokens marked so. Two file reads. The
    # indexes come from +env+'s memories dirs; the limit and
    # context.chars_per_token from Config, which reads the process's ENV
    # and config.yml as the rest of chi self's settings (web.port) do.
    def memory_index_summary(env)
      limit = MemoryIndex::Size.warn_limit
      %w[system project].map { |scope| MemoryIndex::Size.of_scope(scope, env: env).summary(limit) }.join(", ")
    rescue StandardError => e
      "(unreadable: #{e.message})"
    end

    # How many big memories "big memories" names before "+N more".
    BIG_MEMORIES_SHOWN = 5

    # The memories over memory.entry_warn_tokens in both scopes, largest
    # first, "name ~5.6k tokens (system, from samagotchi-system)": each
    # memory_read of one pays its size, and a memory already over gets no
    # crossing note. A bundle's memory says whose it is (upstream's to
    # tighten). "none" when there are none, "off" with the limit 0. A scope
    # that can't be read is named instead.
    def big_memories_summary(env)
      limit = MemoryIndex::EntrySize.warn_limit
      return "off (memory.entry_warn_tokens 0)" unless limit.positive?

      big = []
      unreadable = []
      %w[system project].each do |scope|
        big.concat(MemoryIndex::EntrySize.over_limit(scope, limit: limit, env: env))
      rescue StandardError => e
        unreadable << "#{scope} memories unreadable: #{e.message}"
      end
      shown = big.sort_by { |size| [-size.tokens, size.scope, size.name] }.first(BIG_MEMORIES_SHOWN).map { |size| big_memory(size, env) }
      shown << "+#{big.size - BIG_MEMORIES_SHOWN} more" if big.size > BIG_MEMORIES_SHOWN
      parts = shown + unreadable.map { |text| "(#{text})" }
      parts.empty? ? "none" : parts.join(", ")
    end

    def big_memory(size, env)
      owner = InstalledBundles.claimants("#{size.name}.md", scope: size.scope, dir: MemoryPaths.bundles_dir(env: env)).first
      where = [size.scope, ("from #{owner}" if owner)].compact.join(", ")
      "#{size.name} ~#{MemoryIndex::Size.count_text(size.tokens)} tokens (#{where})"
    rescue StandardError
      "#{size.name} ~#{MemoryIndex::Size.count_text(size.tokens)} tokens (#{size.scope})"
    end

    def with_presence(path)
      File.exist?(path) ? path : "#{path} (missing)"
    end

    def hooks_dir(env) = Hooks::Loader.hooks_dir(env)

    # Offline, so only the fallback: the running server's n_ctx wins at runtime.
    # The window config gives the current model (ContextWindow: its
    # models.<key>.window_tokens, its host's, then context.window_tokens or
    # the default) and which of them, as a turn resolves it offline.
    def context_window(env, model = nil)
      tokens, where = model_window(env, model) || ContextWindow.configured(env: env).to_h.values_at(:tokens, :source)
      "#{tokens} (#{where}; the server's n_ctx wins at runtime)"
    end

    # [tokens, "models: KEY" | "hosts.NAME"], or nil when neither is set.
    def model_window(env, model)
      Degrade.call(:config, "model_window_unreadable") do
        return nil unless model

        effective = effective_model(model, env)
        window = effective.window_setting
        return nil unless window
        return [window.tokens, "hosts.#{effective.host_name}"] if window.source == :host_setting

        [window.tokens, "models: #{effective.lookup.model(:window_tokens).key}"]
      end
    end

    SESSION_MODEL_ENV = "SAMAGOTCHI_SESSION_MODEL"
    # PARENT_SESSION_ENV is set in self_report/plugins.rb (loaded above), which reads it too.
    # The session's own thinking level, beside its model (Builtins.parent_env).
    SESSION_THINKING_ENV = "SAMAGOTCHI_SESSION_THINKING"
    # The session's own reasoning_history level (Builtins.parent_env).
    SESSION_REASONING_HISTORY_ENV = "SAMAGOTCHI_SESSION_REASONING_HISTORY"

    # The model of the session this chi self runs in (its execute exports
    # SAMAGOTCHI_SESSION_MODEL, the resolved ref, live after /model); nil
    # outside a session's commands.
    def session_model(env)
      name = env[SESSION_MODEL_ENV].to_s.strip
      name.empty? ? nil : name
    end

    # "splash:x (this session abcd1234; default main:y)", "main:y (this
    # session abcd1234, the default)", or outside a session "main:y (default)".
    def model_label(model, default, env)
      shown = served_label(model, env)
      return "#{shown} (default)" unless session_model(env)

      id = env[PARENT_SESSION_ENV].to_s
      session = id.empty? || id == "chi" ? "this session" : "this session #{id[0, 8]}"
      return "#{shown} (#{session}, the default)" if default && same_model?(model, default, env)

      "#{shown} (#{session}; default #{default || "not configured"})"
    end

    # A served model (main:served) with what its host serves now, from one
    # bounded listing ("main:served → q8"), or why it can't run ("main:served
    # (host main lists 3 models (a, b, c))"); any other model as it is. The
    # listing goes first, so the rows after it (model key, host, served
    # model) read the id it found.
    def served_label(model, env)
      now = registry(env).refresh_served!(model, max_age: 0)
      return model unless now
      return "#{model} → #{now.id}" if now.id
      return "#{model} (#{now.refusal.split(";").first})" if now.refusal

      "#{model} (unknown: #{now.error&.message.to_s[0, 80]})"
    rescue StandardError => e
      "#{model} (unknown: #{e.class})"
    end

    def same_model?(one, other, env)
      Degrade.call(:config, "model_ref_unresolved", fallback: false) do
        return true if one == other

        HostConfig.model_ref(one, env: env).ref == HostConfig.model_ref(other, env: env).ref
      end
    end

    # The memory overlay key (ModelOverlay.key_for the bare id, as the
    # engine keys memory_write current_model_only): which `<name>.<key>.md`
    # overlays are this model's.
    def model_key_for(model, env)
      ModelOverlay.key_for(registry(env).sent_model_id(model)) || "-"
    rescue StandardError
      ModelOverlay.key_for(model) || "-"
    end

    # "model_notes_deepseek (system, 612 chars)": the model notes a prompt
    # of +model+ loads (ModelNotes: matched on its bare id and key, the
    # session's --mute list left out when chi self runs in one), "none"
    # without any. Read from the memories dirs now: a session's prompt
    # takes them at its next build (/stats names the ones it carries).
    def model_notes_for(model, env)
      bare = registry(env).sent_model_id(model)
      key = ModelOverlay.key_for(bare)
      notes = ModelNotes.for(name: bare, key: key, fallback_key: fallback_model_key(model, key, env),
                             muted: session_muted(env), env: env, warn: false)
      text = PromptNote.text(notes.map { |note| PromptNote.from_note(note) })
      text.empty? ? "none" : text
    rescue StandardError => e
      "(unreadable: #{e.message})"
    end

    # The overlay key read when the key has none (SystemPrompt::ModelIdentity
    # #fallback_key): the key of the name the model was typed as, when the
    # session chi self runs in has one (an alias), else of the name chi self
    # reports. nil when that is the key itself. Read-only, never raising.
    def fallback_model_key(model, key, env)
      Degrade.call(:model, "fallback_key_unresolved") do
        typed = session_typed_model(env) || model
        typed_name = registry(env).parse_qualified_model(typed).last
        # A typed `served` keys nothing of its own (ModelBinding#sync_model_key!).
        typed_key = ServedRef.word?(typed_name) ? nil : ModelOverlay.key_for(typed_name)
        typed_key == key ? nil : typed_key
      end
    end

    # The model name the session chi self runs in was typed as (an alias),
    # its model_typed, else nil.
    def session_typed_model(env)
      Degrade.call(:config, "session_typed_model_unreadable") do
        id = env[PARENT_SESSION_ENV].to_s
        return nil if id.empty? || !Session.valid_id?(id)

        state_dir = Session.default_state_dir(env: env)
        return nil unless Session.exist?(id, state_dir: state_dir)

        session = Session.load(id, state_dir: state_dir)
        typed = session.model_typed.to_s.strip
        typed.empty? ? nil : typed
      end
    end

    # The --mute list of the session chi self runs in (its execute exports
    # SAMAGOTCHI_PARENT_SESSION); [] outside one.
    def session_muted(env)
      Degrade.call(:config, "session_mutes_unreadable", fallback: []) do
        id = env[PARENT_SESSION_ENV].to_s
        return [] if id.empty? || !Session.valid_id?(id)

        state_dir = Session.default_state_dir(env: env)
        return [] unless Session.exist?(id, state_dir: state_dir)

        MutedMemories.normalize_list(Session.load(id, state_dir: state_dir).muted_memory_names)
      end
    end

    def model_name
      ModelProfile.required_model_name
    rescue ArgumentError
      nil
    end

    # `chi self --model`, the desktop helper's hint: the default as the ref
    # it resolves to (an alias applied, ModelRef), as `chi models` names it.
    def model_ref_name(env: ENV)
      name = model_name
      name && HostConfig.model_ref(name, env: env).ref
    end

    # Routed without model discovery, so an unqualified name may land on
    # another host at runtime after /models.
    def loop_for(model, env)
      entry = registry(env).resolve(model).entry
      return "-" unless entry

      return "native (raw prompt)" unless entry.chat?

      entry.dialect ? "chat (api: #{entry.api}, dialect: #{entry.dialect})" : "chat (api: #{entry.api})"
    end

    NO_PROPS = "reported per turn (the server has no /props)"

    # chi self's one server call: a single-model llama.cpp answers any name
    # with the model it loaded, and its /props names it (model_alias). One
    # GET with the probe's short timeouts; a remote host isn't asked. A local
    # chat host (api: openai or anthropic) has no /props, so it gets its model list
    # with the same timeouts: up/down and the ids it serves.
    def served_model_for(model, env)
      hosts = registry(env)
      target = hosts.resolve(model)
      entry = target.entry
      bare = target.bare_model
      return "-" unless entry
      return "reported per turn (remote host)" if entry.remote?
      return chat_served_model_for(entry, bare, env) if entry.chat?

      client = hosts.client_for(entry)
      props = client.server_props(model: bare)
      return NO_PROPS if props.nil? || props.status == :http_error
      return "unknown (the server didn't answer; is it running?)" if props.status == :network_error

      served = ServedModel.from_props(props)
      return "unknown (no answer from the server's /props)" unless served

      expected = entry.models&.dig(bare.to_s.downcase)&.serves?(served)
      ServedModel.differs?(bare, served) && !expected ? "#{served} (not #{bare}: the server serves its own model)" : served
    rescue StandardError => e
      "unknown (#{e.class})"
    end

    # A local chat host's reachability: its model list through its own
    # adapter (LLM::Adapters, not the registry's cached one) with the native
    # probe's short timeouts (Client's /props probe), no retry. Up with the
    # ids it serves, down when it doesn't answer.
    def chat_served_model_for(entry, bare, env)
      adapter = LLM::Adapters.for(entry, open_timeout: Client::CONTEXT_WINDOW_PROBE_OPEN_TIMEOUT,
                                         timeout: Client::CONTEXT_WINDOW_PROBE_READ_TIMEOUT, retries: false, env: env)
      ids = adapter.list_models.map(&:id).reject(&:empty?)
      return "up (no models listed)" if ids.empty?

      note = ids.any? { |id| id.casecmp?(bare.to_s) } ? "" : " (not #{bare})"
      "up: #{ids.join(", ")}#{note}"
    rescue LLM::ProviderError => e
      # A status (an error, or a 3xx such as a proxy's login page) is down;
      # a 200 whose body isn't a model list (ProtocolError) is up.
      return "down (HTTP #{e.status})" if e.status

      e.is_a?(LLM::ProtocolError) ? "up (no models listed)" : "down (the server didn't answer; is it running?)"
    rescue StandardError
      "down (the server didn't answer; is it running?)"
    end

    # Offline, so no /props probe: where nothing is configured, a native
    # llama.cpp host's chat template decides at runtime.
    def profile_for(model, env)
      effective = effective_model(model, env)
      return "name-based (chat API: only strips thoughts)" if effective.entry&.chat?

      lookup = effective.lookup
      result = ModelProfile.resolve(names: effective.names, entry: effective.entry, client: nil, bare_model: effective.bare,
                                    override: lookup.global("model.profile"), models: lookup.models)
      name = result.profile.name
      case result.source
      when :config then "#{name} (config #{result.detail})"
      when :cli, :env then "#{name} (#{result.source})"
      else
        given = result.source == :name ? "name says #{name}" : "default #{name}"
        "from the server at runtime (#{given})"
      end
    end

    # The model's thinking level and where it came from (Thinking.resolve);
    # in a session's commands its own level first (SAMAGOTCHI_SESSION_THINKING).
    def thinking_for(model, env)
      session = session_model(env) ? Thinking.session_level(env[SESSION_THINKING_ENV]) : nil
      Thinking.explain(effective_model(model, env).lookup, session: session).label
    rescue StandardError => e
      "(unknown: #{e.message})"
    end

    # Which of its reasoning the model gets back and where that came from
    # (ReasoningHistory.resolve); in a session's commands its own level
    # first (SAMAGOTCHI_SESSION_REASONING_HISTORY); a native host keeps the
    # running turn's on its own.
    def reasoning_history_for(model, env)
      effective = effective_model(model, env)
      return "native loop: the running turn's, always" unless effective.entry&.chat?

      session = session_model(env) ? ReasoningHistory.session_level(env[SESSION_REASONING_HISTORY_ENV]) : nil
      ReasoningHistory.label(*ReasoningHistory.resolve(effective.lookup, session: session))
    rescue StandardError => e
      "(unknown: #{e.message})"
    end

    # The hosts chi self reads (HostRegistry.current: the process's shared
    # one for ENV, a fresh one for another env).
    def registry(env) = HostRegistry.current(env: env)

    # +model+ as chi self reads its settings (EffectiveModel: every layer
    # through its ModelLookup, with +env+). Raises as HostRegistry#resolve does.
    # @return [EffectiveModel]
    def effective_model(model, env)
      EffectiveModel.of(registry(env), ModelChoice.new(name: model, typed: model))
    end

    def host_for(model, env)
      target = registry(env).resolve(model)
      entry = target.entry
      bare = target.bare_model
      return "(no hosts configured)" unless entry

      suffix = bare && bare != model ? " as #{bare}" : ""
      location = entry.url || "#{entry.host}:#{entry.port}"
      "#{entry.name} #{location}#{suffix}"
    end

    # The variable the host's API key comes from and whether it is set, or
    # comes from the Keychain (HostKeys); the key itself is never shown.
    def api_key_for(model, env)
      name = registry(env).resolve(model).entry&.api_key_env
      return "-" unless name

      state = { env: "set", keychain: "keychain" }.fetch(HostKeys.source(name, env: env), "unset")
      "#{name} (#{state})"
    end

    # The Chi Helper app's version against this chi's (read from its
    # Info.plist and launch file; no process or Services checks: chi desktop
    # status has those). An older app is fine while its sources are unchanged.
    def desktop_summary(env)
      return "- (macOS only)" unless Desktop.supported?

      helper = Desktop::MacOS.new(env: env)
      version = helper.app_version
      return "not installed" unless version
      return "#{version} (matches)" if version == VERSION

      helper.stale? ? "#{version} (chi is #{VERSION}: chi update)" : "#{version} (up to date for chi #{VERSION})"
    end

    # The chi home (home.json): its ruby and newest chi, and whether this
    # chi (the one answering) runs on it.
    def home_summary(env)
      home = ChiHome.read(path: ChiHome.path(env: env))
      return "none (chi home set records one)" unless home

      problem = ChiHome.problem(home)
      return "#{home.ruby} (unusable: #{problem})" if problem

      label = "#{home.ruby} (chi #{home.newest_version})"
      return "#{label}; this chi is a source checkout" unless InstalledGem.spec
      return label if HomeNotice.home?(home)
      return "#{label}; this chi is #{VERSION}" if home.running_here?

      "#{label}; this chi runs on #{RbConfig.ruby}"
    rescue ChiHome::Invalid => e
      "(invalid: #{e.message})"
    end

    # What this session's worker took from the project (ProjectEnv's marker,
    # exported to the tools it runs): "mise (ruby PATH)" or "none (why)".
    def project_env_summary(env)
      kind, detail = env[ProjectEnv::MARKER_ENV].to_s.split(":", 2)
      case kind
      when "mise" then "mise (ruby #{detail})"
      when "none" then "none (#{detail})"
      else "- (not run by a session's worker)"
      end
    end

    # Inside a session whose worker answers, and only when a plugin runs
    # another version than the installed one or failed: one row
    # (Plugins.summary). [] otherwise, and when the answer can't be read:
    # plain chi self never fails for this row (one log line).
    def plugins_row(env)
      summary = Plugins.summary(env: env)
      summary ? [["plugins", summary]] : []
    rescue StandardError => e
      Log.warn(:plugins, "self_plugins_row_failed", error: e.class.name, msg: e.message.to_s[0, 300])
      []
    end

    # "samagotchi-system 0.1.5 (shipped 0.1.5), other 1.0.0"
    def bundles_summary
      shipped = Degrade.call(:memory, "shipped_bundle_unreadable") do
        BundleManifest.read(dir: MemoryBundle::SystemBundle::GEM_BUNDLE_DIR).version
      end
      installed = InstalledBundles.each.map do |name, bundle|
        version = bundle.version || "?"
        label = "#{name} #{version}"
        label += " (shipped #{shipped})" if name == MemoryBundle::SystemBundle::BUNDLE_NAME
        behind = bundle.behind_files
        label += " (#{InstalledBundles::FileStanding.behind_count(behind.size, unsure: behind.any?(&:unsure))})" if behind.any?
        label
      end
      installed.empty? ? "(none installed; shipped system bundle #{shipped || "?"})" : installed.join(", ")
    end
  end
end
