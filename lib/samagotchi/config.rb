# frozen_string_literal: true

require "yaml"
require "uri"
require_relative "log"
require_relative "model_ref"
require_relative "paths"
require_relative "config/file_problem"
require_relative "config/on_demand"
require_relative "config/restart_watch"

module Samagotchi
  # Which LLM context strategy a turn runs under; it reads Config.
  autoload :LLMContextStrategy, File.expand_path("llm_context_strategy", __dir__)
  # A hosts.<name>.models entry and its price; they read ConfigFile.
  autoload :HostModel, File.expand_path("host_model", __dir__)
  autoload :ModelPrice, File.expand_path("model_price", __dir__)
  # Parses the thinking: levels of host and model entries (it needs Config).
  autoload :Thinking, File.expand_path("thinking", __dir__)
  # One hosts: entry; it needs ConfigFile's readers.
  autoload :HostConfig, File.expand_path("host_config", __dir__)
  # One models: entry, and one field found in them; they need ConfigFile's readers.
  autoload :ModelSettings, File.expand_path("model_settings", __dir__)
  autoload :ModelSetting, File.expand_path("model_settings", __dir__)
  # The per-model/host seconds a cut waits (like Thinking for the level).
  autoload :SteerCutAfter, File.expand_path("steer_cut_after", __dir__)
  # A refused --set (Config.coerce! raises its Error), and recap.sentences'
  # check (IdleRecap::RecapPrompt): both load on first use.
  autoload :SessionConfig, File.expand_path("session_config", __dir__)
  autoload :IdleRecap, File.expand_path("idle_recap", __dir__)

  # Unified configuration registry implementing the implicit convention:
  #   ENV    SAMAGOTCHI_ATTR            (UPPER + prefix + _ = nesting)
  #   YAML   attr: / nested: {param:}   (lower snake, dot = nesting, Option A leaf keeps _)
  #   CLI    --attr / --nested-param    (kebab, _ → - for both section and leaf)
  #
  # Sections may not contain _ or - (lower alnum only). Leaves keep snake_case
  # in YAML (base_url) and kebab in CLI (base-url) via registry derivation.
  # Unknown underscore CLI (--recap_base_url) is rejected as unknown.
  #
  # Tiers (expose): :env, :config, :cli subsets. Only exposed layers are read.
  # Maps (hosts, hooks, model_aliases) are excluded from the registry — they are
  # handled by ConfigFile (same file, below), which reads the *same* parsed YAML
  # through ConfigFile.read_yaml so the file is parsed once per change.
  module Config
    # invalid: what an enum's or an integer's invalid value falls to, when not
    # the default (guardrails.parent_answers: the strictest).
    # session: true for a key a session may set for itself (chi --set KEY=VALUE,
    # SessionConfig; its value is read through Config.get(key, session:)),
    # check: a lambda that takes a typed value and returns nil, or the
    # "takes ..." phrase a refused --set names (recap.sentences' N or N-M).
    Entry = Struct.new(:key, :yaml_path, :type, :default, :expose, :enum_values, :yaml_aliases, :lifecycle, :invalid,
                       :session, :check, keyword_init: true) do
      def env_key
        "SAMAGOTCHI_" + yaml_path.map { |p| p.upcase }.join("_")
      end

      def cli_flag
        "--" + yaml_path.join("-").tr("_", "-")
      end

      def section
        yaml_path.first
      end

      def cli_exposed?
        expose.include?(:cli)
      end

      def env_exposed?
        expose.include?(:env)
      end

      def config_exposed?
        expose.include?(:config)
      end

      # Whether a session may set the key for itself (chi --set).
      def session? = session == true
    end

    # Section names: lower alnum only, no _ or -.
    SECTION_RE = /\A[a-z0-9]+\z/
    LEAF_RE    = /\A[a-z0-9_]+\z/
    # The agent CLIs the desktop helper lists in kitty and tmux by default.
    DESKTOP_AGENTS = "claude|codex|gemini|aider|opencode|cursor-agent|amp|goose"
    LIFECYCLES = %i[
      new_session session_creation worker_start next_broadcast next_retention_sweep next_invocation next_lifecycle_decision
      next_matching_use next_tool_or_approval process_start next_context_poll prompt_rebuild next_turn_start
      next_request_or_turn_end next_update desktop_update web_start next_cli_run next_empty_answer_retry
      next_history_access next_matching_turn_display_poll_write next_pane_lookup
    ].freeze

    # llm_context.policy's default: the sentence forget_outputs' description
    # carries (ToolDeclarations::FORGET_OUTPUTS_POLICY), the plan's D7 line,
    # adapted from CLM's steering example.
    DEFAULT_LLM_CONTEXT_POLICY = "Tidy at subtask boundaries: once a subtask is done, forget its tool outputs and note " \
                                 "what it established; keep anything you'll still edit against."

    ENTRIES = [
      # universal – env+config+cli
      Entry.new(key: "default.model",            yaml_path: %w[default model],            type: :string, default: nil,              expose: %i[env config cli], lifecycle: :new_session),
      # The prompt profile for every model in this process (ModelProfile::NAMES).
      # No config key: per-model and per-host profiles live in models: and hosts:.
      Entry.new(key: "model.profile",            yaml_path: %w[model profile],            type: :enum,   default: nil,              expose: %i[env cli], enum_values: %w[qwen36 gemma4]),
      Entry.new(key: "server.host",              yaml_path: %w[server host],               type: :string, default: "localhost",     expose: %i[env config cli], lifecycle: :worker_start),
      Entry.new(key: "server.port",              yaml_path: %w[server port],               type: :integer, default: 8080,            expose: %i[env config cli], lifecycle: :worker_start),
      Entry.new(key: "server.open_timeout",      yaml_path: %w[server open_timeout],       type: :integer, default: 10,              expose: %i[env config cli], lifecycle: :worker_start),
      Entry.new(key: "server.read_timeout",      yaml_path: %w[server read_timeout],       type: :integer, default: 600,            expose: %i[env config cli], lifecycle: :worker_start),
      # Seconds a streamed answer may take to show its first text, reasoning
      # or tool call, for every host; 0 = off. Unset: 120 on remote hosts,
      # off on local ones. hosts.<name>.first_token_timeout wins.
      Entry.new(key: "server.first_token_timeout", yaml_path: %w[server first_token_timeout], type: :integer, default: nil,          expose: %i[env config], lifecycle: :worker_start),
      # Seconds a streamed answer that showed something may go without
      # showing more (keep-alives don't count), for every host; 0 = off.
      # Unset: 120 on remote hosts, off on local ones.
      # hosts.<name>.stream_idle_timeout wins.
      Entry.new(key: "server.stream_idle_timeout", yaml_path: %w[server stream_idle_timeout], type: :integer, default: nil,          expose: %i[env config], lifecycle: :worker_start),

      # Both session-settable (chi --set recap.enabled=false): RecapSetup reads them through the session's layer.
      Entry.new(key: "recap.enabled",            yaml_path: %w[recap enabled],             type: :bool,   default: nil,              expose: %i[env config], lifecycle: :worker_start,
                session: true),
      Entry.new(key: "recap.model",              yaml_path: %w[recap model],               type: :string, default: nil,              expose: %i[env config cli], lifecycle: :worker_start),
      Entry.new(key: "recap.base_url",           yaml_path: %w[recap base_url],            type: :string, default: nil,              expose: %i[env config cli], lifecycle: :worker_start),
      Entry.new(key: "recap.host_ref",           yaml_path: %w[recap host_ref],            type: :string, default: nil,              expose: %i[env config cli], yaml_aliases: %w[host], lifecycle: :worker_start),
      Entry.new(key: "recap.inactivity",         yaml_path: %w[recap inactivity],          type: :float,   default: nil,             expose: %i[env config cli], lifecycle: :worker_start),
      Entry.new(key: "recap.timeout",            yaml_path: %w[recap timeout],             type: :float,   default: nil,             expose: %i[env config cli], lifecycle: :worker_start),
      Entry.new(key: "recap.min_user_turns",     yaml_path: %w[recap min_user_turns],      type: :integer, default: nil,             expose: %i[env config cli], lifecycle: :worker_start),
      # "N-M" or "N" sentences (1-10); unset = 2-4. Parsed by RecapPrompt.sentences_range.
      Entry.new(key: "recap.sentences",          yaml_path: %w[recap sentences],           type: :string,  default: nil,             expose: %i[env config cli], lifecycle: :worker_start,
                session: true,
                check: ->(value) { "N or N-M (1-#{IdleRecap::RecapPrompt::MAX_SENTENCES})" unless IdleRecap::RecapPrompt.sentences_range(value) }),

      # chi broadcast (Broadcast::Recipients, Broadcast::Tags): a session that ended no turn in this many hours (and
      # no worker runs) gets no broadcast; a ticket id in the note and in a session's branch or prompts
      # delivers it there without triage.
      Entry.new(key: "broadcast.active_hours",   yaml_path: %w[broadcast active_hours],   type: :float,   default: 8.0,             expose: %i[env config], lifecycle: :next_broadcast),
      Entry.new(key: "broadcast.ticket_pattern", yaml_path: %w[broadcast ticket_pattern], type: :string,  default: '\b[A-Z][A-Z0-9]+-\d+\b', expose: %i[env config], lifecycle: :next_broadcast),
      # The triage model that judges a recipient no tag matched (Broadcast::TriageModel): unset, recap.*'s, then
      # default.model. At most triage_parallel requests at a time, all within triage_deadline seconds (the rest are
      # delivered unchecked); a logprob P(yes) under threshold skips the session.
      Entry.new(key: "broadcast.triage_model",   yaml_path: %w[broadcast triage_model],   type: :string,  default: nil,             expose: %i[env config], lifecycle: :next_broadcast),
      Entry.new(key: "broadcast.triage_host_ref", yaml_path: %w[broadcast triage_host_ref], type: :string, default: nil,            expose: %i[env config], lifecycle: :next_broadcast),
      Entry.new(key: "broadcast.triage_base_url", yaml_path: %w[broadcast triage_base_url], type: :string, default: nil,            expose: %i[env config], lifecycle: :next_broadcast),
      Entry.new(key: "broadcast.triage_parallel", yaml_path: %w[broadcast triage_parallel], type: :integer, default: 4,             expose: %i[env config], lifecycle: :next_broadcast),
      Entry.new(key: "broadcast.triage_deadline", yaml_path: %w[broadcast triage_deadline], type: :float,  default: 20.0,           expose: %i[env config], lifecycle: :next_broadcast),
      Entry.new(key: "broadcast.threshold",      yaml_path: %w[broadcast threshold],      type: :float,   default: 0.5,             expose: %i[env config], lifecycle: :next_broadcast),

      Entry.new(key: "session.retention_days",        yaml_path: %w[session retention_days],        type: :integer, default: 14,   expose: %i[env config cli], lifecycle: :next_retention_sweep),
      Entry.new(key: "session.max_count",             yaml_path: %w[session max_count],             type: :integer, default: 500,  expose: %i[env config cli], lifecycle: :next_retention_sweep),
      Entry.new(key: "session.keep_status",           yaml_path: %w[session keep_status],           type: :string, default: "", expose: %i[env config cli], lifecycle: :next_retention_sweep),
      Entry.new(key: "session.sweep_interval_hours",  yaml_path: %w[session sweep_interval_hours],  type: :integer, default: 24,   expose: %i[env config cli], lifecycle: :next_retention_sweep),
      Entry.new(key: "session.idle_exit_minutes",     yaml_path: %w[session idle_exit_minutes],     type: :float,   default: 30.0, expose: %i[env config cli], lifecycle: :worker_start),
      # Tools follow the project: a worker applies its folder's `mise env` at start (ProjectEnv); off keeps the spawner's env.
      Entry.new(key: "session.project_env",           yaml_path: %w[session project_env],           type: :enum,    default: "mise", expose: %i[env config], enum_values: %w[mise off], lifecycle: :worker_start),
      # false: a continue's carry note holds the previous link's recap only (SessionChain.note_text), not its last answer too.
      Entry.new(key: "session.carry_last_answer",     yaml_path: %w[session carry_last_answer],     type: :bool,    default: true,  expose: %i[env config], lifecycle: :next_lifecycle_decision),
      # false: a session nothing happened in is deleted when it is left (SessionManager.discardable?).
      Entry.new(key: "session.keep_empty",            yaml_path: %w[session keep_empty],            type: :bool,    default: false, expose: %i[env config], lifecycle: :next_lifecycle_decision),
      # A session's messages in their own file beside <id>.json (SessionMessages, split): a save appends instead of
      # rewriting the whole session. A session read split stays split whatever this says.
      Entry.new(key: "session.split_messages",        yaml_path: %w[session split_messages],        type: :bool,    default: true, expose: %i[env config], lifecycle: :next_lifecycle_decision),
      # The most sessions one session may have delegated and still running (the delegate tool); a guard against a runaway model.
      Entry.new(key: "session.max_children",          yaml_path: %w[session max_children],          type: :integer, default: 4,     expose: %i[env config], lifecycle: :next_lifecycle_decision),
      # A delegate child's turn end reaches its parent (ChildReports): wake runs an idle parent's turn for it, queue waits
      # for the parent's next turn, off is the old behaviour (only delegate_result asks).
      Entry.new(key: "session.delegate_reports",      yaml_path: %w[session delegate_reports],      type: :enum,    default: "wake", expose: %i[env config], enum_values: %w[wake queue off], lifecycle: :next_lifecycle_decision),
      # A background task this session started that finishes unseen (TaskWatch): wake runs an idle session's turn for
      # it, queue leaves a plain note for the next turn, off is the old behaviour (the model looks when it chooses).
      Entry.new(key: "session.task_wakes",            yaml_path: %w[session task_wakes],            type: :enum,    default: "wake", expose: %i[env config], enum_values: %w[wake queue off], lifecycle: :next_lifecycle_decision),
      # Turns a parent runs for delegate reports in a row with no human input; past it reports wait for the next turn.
      Entry.new(key: "session.max_wakes",             yaml_path: %w[session max_wakes],             type: :integer, default: 10,    expose: %i[env config], lifecycle: :next_lifecycle_decision),
      # Minutes an approval or the model's question waits; 0 = never closes; unset: 30 in a turn nobody is there for (UnansweredLimit).
      Entry.new(key: "session.unanswered_minutes",    yaml_path: %w[session unanswered_minutes],    type: :integer, default: nil,   expose: %i[env config], lifecycle: :next_tool_or_approval, invalid: 0, session: true, check: ->(value) { "0 or more" unless value >= 0 }),

      # Durable schedules (docs/scheduling.md): chi schedule tick, run by
      # cron/systemd, or by chi web's hub when schedule.auto_tick is on.
      Entry.new(key: "schedule.auto_tick",            yaml_path: %w[schedule auto_tick],            type: :bool,    default: false, expose: %i[env config], lifecycle: :next_cli_run),
      Entry.new(key: "schedule.tick_interval_minutes", yaml_path: %w[schedule tick_interval_minutes], type: :integer, default: 5,    expose: %i[env config], lifecycle: :next_cli_run),
      Entry.new(key: "schedule.default_keep_links",   yaml_path: %w[schedule default_keep_links],   type: :integer, default: 5,     expose: %i[env config], lifecycle: :next_cli_run),
      Entry.new(key: "schedule.default_max_failures", yaml_path: %w[schedule default_max_failures],  type: :integer, default: 3,    expose: %i[env config], lifecycle: :next_cli_run),
      Entry.new(key: "schedule.default_max_skips",    yaml_path: %w[schedule default_max_skips],     type: :integer, default: 12,   expose: %i[env config], lifecycle: :next_cli_run),
      Entry.new(key: "schedule.default_catch_up",     yaml_path: %w[schedule default_catch_up],      type: :enum,    default: "once", expose: %i[env config], enum_values: %w[once none], lifecycle: :next_cli_run),
      # What one chain and one machine may hold, so a routine that re-schedules itself cannot multiply its entries.
      Entry.new(key: "schedule.max_per_session",      yaml_path: %w[schedule max_per_session],      type: :integer, default: 10,    expose: %i[env config], lifecycle: :next_cli_run),
      Entry.new(key: "schedule.max_total",            yaml_path: %w[schedule max_total],            type: :integer, default: 50,    expose: %i[env config], lifecycle: :next_cli_run),
      # How long a schedule's condition (--if CMD) may run before it is killed and counted as a failure (1..300).
      Entry.new(key: "schedule.condition_timeout_seconds", yaml_path: %w[schedule condition_timeout_seconds], type: :integer, default: 30, expose: %i[env config], lifecycle: :next_cli_run),

      # Images sent to a model (ImageStore): the long side they are downscaled
      # to, the most bytes one may take (bigger → re-encoded as jpeg), and how
      # many one request carries (older ones become placeholders).
      Entry.new(key: "image.max_side",           yaml_path: %w[image max_side],           type: :integer, default: 1568,            expose: %i[env config], lifecycle: :next_matching_use),
      Entry.new(key: "image.max_bytes",          yaml_path: %w[image max_bytes],          type: :integer, default: 3_750_000,       expose: %i[env config], lifecycle: :next_matching_use),
      Entry.new(key: "image.max_per_request",    yaml_path: %w[image max_per_request],    type: :integer, default: 20,              expose: %i[env config], lifecycle: :next_matching_use),

      # The guardrails settings are config.yml only: a parent agent must not switch a child's guardrails off from its
      # own environment (SAMAGOTCHI_GUARDRAILS_ENABLED=false). SessionManager.spawn_options unsets them for a worker too.
      Entry.new(key: "guardrails.enabled",       yaml_path: %w[guardrails enabled],       type: :bool,   default: true,             expose: %i[config], lifecycle: :next_tool_or_approval),
      # Which rules vote: auto (the default) leaves out the rules tagged `modes: [strict]`; strict runs them all. An unknown
      # value warns and is auto.
      Entry.new(key: "guardrails.mode",          yaml_path: %w[guardrails mode],          type: :enum,   default: "auto",           expose: %i[config], enum_values: %w[auto strict], lifecycle: :next_tool_or_approval),
      # Which models get the rules with `models: small` (Guardrails::ModelSize): auto (32B or less by the name's size, an MoE's
      # active size counting), globs on the bare model name or its key, "|"-separated (a YAML list works too), or "" ([]) for none.
      Entry.new(key: "guardrails.small_models",  yaml_path: %w[guardrails small_models],  type: :string, default: "auto",           expose: %i[config], lifecycle: :next_tool_or_approval),
      # Which options a parent agent (chi answer) may pick on a session's question, by their effect
      # (Guardrails::ParentPolicy): hard = deny and plain answers; standard = + spend (Continue); soft = + permit (Allow
      # once). An invalid value is hard, the strictest.
      Entry.new(key: "guardrails.parent_answers", yaml_path: %w[guardrails parent_answers], type: :enum, default: "soft", expose: %i[config], enum_values: %w[hard standard soft], invalid: "hard", lifecycle: :next_tool_or_approval),
      # System 1 (the cheap judgment model that answers the asks a user always allows). Client and settings; in `on`
      # mode GuardrailWiring also reads rules, threshold and min_record for the auto-allow (docs/guardrails.md).
      # off (the default) | audit (judge every ask, log it, never decide) | on. An unknown value warns and is off.
      Entry.new(key: "guardrails.system_one.mode",       yaml_path: %w[guardrails system_one mode],      type: :enum,    default: "off",  expose: %i[config], enum_values: %w[off audit on], lifecycle: :next_tool_or_approval),
      # The rule ids System 1 may answer for ("a|b", or a YAML list, parsed like guardrails.small_models).
      Entry.new(key: "guardrails.system_one.rules",      yaml_path: %w[guardrails system_one rules],      type: :string,  default: nil,    expose: %i[config], lifecycle: :next_tool_or_approval),
      # The rule ids whose record goes by repository (SystemOne::Record): a clean record in one repo says nothing about
      # another. Parsed like rules; [] for none. Others stay whole-rule, so a deny in repo A also holds back repo B.
      Entry.new(key: "guardrails.system_one.repo_rules", yaml_path: %w[guardrails system_one repo_rules], type: :string,  default: "git-merge", expose: %i[config], lifecycle: :next_tool_or_approval),
      # The probability an auto-allow needs, and how many clean records a rule needs before it is trusted.
      Entry.new(key: "guardrails.system_one.threshold",  yaml_path: %w[guardrails system_one threshold],  type: :float,   default: 0.8,   expose: %i[config], lifecycle: :next_tool_or_approval),
      Entry.new(key: "guardrails.system_one.min_record", yaml_path: %w[guardrails system_one min_record], type: :integer, default: 5,     expose: %i[config], lifecycle: :next_tool_or_approval),

      # What every use of System 1 shares: approvals, toolkit suggestions, context candidates and bundles' judgments.
      # The hosts: entry serving /v1/systemone (Splash, or the hosted Jev API); unset: no judgment, so nothing auto-allows.
      Entry.new(key: "system_one.host",       yaml_path: %w[system_one host],       type: :string,  default: nil,  expose: %i[config], lifecycle: :next_tool_or_approval),
      # The judgment model; unset: the host's first model, and no judgment if it names none.
      Entry.new(key: "system_one.model",      yaml_path: %w[system_one model],      type: :string,  default: nil,  expose: %i[config], lifecycle: :next_tool_or_approval),
      # How long one judgment may take, in milliseconds; a judgment that doesn't arrive is no judgment.
      Entry.new(key: "system_one.timeout_ms", yaml_path: %w[system_one timeout_ms], type: :integer, default: 2000, expose: %i[config], lifecycle: :next_tool_or_approval),
      # Save each System 1 ask and what came of it (docs/system-one.md): on (the default) | off.
      Entry.new(key: "system_one.runs", yaml_path: %w[system_one runs], type: :enum, default: "on", expose: %i[config], enum_values: %w[on off], lifecycle: :next_tool_or_approval),

      Entry.new(key: "log.file",                 yaml_path: %w[log file],                 type: :string, default: nil,              expose: %i[env config cli], lifecycle: :process_start),
      Entry.new(key: "log.disable",              yaml_path: %w[log disable],              type: :bool,   default: false,            expose: %i[env config cli], lifecycle: :process_start),
      # debug adds payload dumps (model responses, tool args/results) and fetch lines.
      Entry.new(key: "log.level",                yaml_path: %w[log level],                type: :enum,   default: "info",           expose: %i[env config cli], enum_values: %w[debug info warn error], lifecycle: :process_start),

      Entry.new(key: "status.line",              yaml_path: %w[status line],              type: :string, default: "on",             expose: %i[env config cli], lifecycle: :next_matching_turn_display_poll_write),

      Entry.new(key: "context.status",           yaml_path: %w[context status],           type: :bool,   default: true,             expose: %i[env config cli], lifecycle: :next_matching_turn_display_poll_write),
      Entry.new(key: "context.window_tokens",    yaml_path: %w[context window_tokens],    type: :integer, default: nil,             expose: %i[env config cli], lifecycle: :next_matching_turn_display_poll_write),
      Entry.new(key: "context.chars_per_token",  yaml_path: %w[context chars_per_token],  type: :float,   default: 4.0,             expose: %i[env config cli], lifecycle: :next_matching_turn_display_poll_write),
      # The tokens one scope's memory index (sent with every prompt) may hold before a write that crosses it gets a note
      # (MemoryIndex::Size); 0: no note. `memory:` is its own section, not the `memories:` preload list.
      Entry.new(key: "memory.index_warn_tokens", yaml_path: %w[memory index_warn_tokens], type: :integer, default: 2500,            expose: %i[env config cli], lifecycle: :next_matching_turn_display_poll_write),
      # The memory lists in the first prompt of a restarted worker: as the session sent them when only they changed, with a
      # note of the changes (keep), or always as they are now (fresh). Engine::MemoryListPart.
      Entry.new(key: "memory.index_on_restart",  yaml_path: %w[memory index_on_restart],  type: :enum,    default: "keep",          expose: %i[env config cli], enum_values: %w[keep fresh], lifecycle: :worker_start),
      # The most characters one memory_read result holds (ToolOutputCut cuts it with a line naming the memory file); 0: no
      # fixed cap. memory_read is not cut by max_tool_output_chars (ToolRunner).
      Entry.new(key: "memory.read_max_chars",    yaml_path: %w[memory read_max_chars],    type: :integer, default: 0,               expose: %i[env config cli], lifecycle: :next_matching_use),
      # The tokens one memory may hold (each read of it pays them) before a write that crosses it gets a note
      # (MemoryIndex::EntrySize); 0: no note.
      Entry.new(key: "memory.entry_warn_tokens", yaml_path: %w[memory entry_warn_tokens], type: :integer, default: 5000,            expose: %i[env config cli], lifecycle: :next_matching_turn_display_poll_write),
      Entry.new(key: "context.status_thresholds", yaml_path: %w[context status_thresholds], type: :string, default: "20,40,60,80",    expose: %i[env config cli], lifecycle: :next_matching_turn_display_poll_write),
      # Attached context (ContextSources): how often a source's command runs when it names no --every (seconds; less
      # than 30 counts as 30).
      Entry.new(key: "context.every_seconds",    yaml_path: %w[context every_seconds],    type: :integer, default: 300,             expose: %i[env config], lifecycle: :next_context_poll),
      # Whether a source's update with wake: true may start a turn in a live, idle session (Worker; one per source per
      # 10 minutes, within session.max_wakes); false: it waits as a note for the next turn. A peer agent's messages
      # aren't attached context: peer.turns is theirs.
      Entry.new(key: "context.wake",             yaml_path: %w[context wake],             type: :bool,   default: true,             expose: %i[env config cli], lifecycle: :next_matching_turn_display_poll_write),
      # A peer agent's messages (its mailbox, chi peer say; a peer a loaded bundle declares): wake turns in a row they
      # may start with no input typed in the web or a TUI (within session.max_wakes; an agreeing message's closing
      # wake isn't counted here); then they wait as notes, and the say's line says so. 0: a peer's message never
      # wakes chi. Not context.wake's: that is attached context's only.
      Entry.new(key: "peer.turns",               yaml_path: %w[peer turns],               type: :integer, default: 3,               expose: %i[env config cli], lifecycle: :next_matching_turn_display_poll_write),
      # A pairing the model sends to after this many minutes with no exchange (no send, no message from the peer,
      # no pairing, one continue back included) is dormant: the send asks the owner first in a turn they started
      # from the web or a TUI, and is refused in any other. 0: never asks.
      Entry.new(key: "peer.quiet_minutes",       yaml_path: %w[peer quiet_minutes],       type: :integer, default: 30,              expose: %i[env config cli], lifecycle: :next_matching_turn_display_poll_write),
      # The candidate judge (ContextJudge): off (no conversation text goes to a System 1 host); audit (asks and logs
      # context_candidates.jsonl, attaches nothing); on (ContextCandidateChoice: p ≥ threshold attaches quietly,
      # offer_threshold ≤ p < threshold shows one card). Its host and model are system_one.host and .model.
      # reask_after_turns: the owner prompts after a judged ask before its one re-ask.
      Entry.new(key: "context.candidates.mode",  yaml_path: %w[context candidates mode],  type: :enum,   default: "off", expose: %i[config], enum_values: %w[off audit on], lifecycle: :next_matching_turn_display_poll_write),
      Entry.new(key: "context.candidates.threshold", yaml_path: %w[context candidates threshold], type: :float, default: 0.8, expose: %i[config], lifecycle: :next_matching_turn_display_poll_write),
      Entry.new(key: "context.candidates.offer_threshold", yaml_path: %w[context candidates offer_threshold], type: :float, default: 0.6, expose: %i[config], lifecycle: :next_matching_turn_display_poll_write),
      Entry.new(key: "context.candidates.reask_after_turns", yaml_path: %w[context candidates reask_after_turns], type: :integer, default: 3, expose: %i[config], lifecycle: :next_matching_turn_display_poll_write),

      # Check this (ObjectivesCheck): a cheap configured model for its one side request; nil is the session's.
      Entry.new(key: "objectives.check_model", yaml_path: %w[objectives check_model], type: :string, default: nil, expose: %i[config], lifecycle: :next_matching_turn_display_poll_write),
      # The tracker (ObjectivesTrack): on, it also reads the list by itself after an owner's turn that did work and
      # recorded no move (on objectives.check_model); off, only /objectives track and Where are we? do.
      Entry.new(key: "objectives.tracker", yaml_path: %w[objectives tracker], type: :enum, default: "off", expose: %i[config], enum_values: %w[off on], lifecycle: :next_matching_turn_display_poll_write),
      # System 1 on the objectives (ObjectivesAudit): audit saves a yes/no per active objective on what comes in and goes
      # out, acted on by nothing; off (no conversation text goes to a System 1 host for it). Host and model: system_one.*.
      Entry.new(key: "objectives.system_one", yaml_path: %w[objectives system_one], type: :enum, default: "off", expose: %i[config], enum_values: %w[off audit], lifecycle: :next_matching_turn_display_poll_write),

      # What the model is sent of the conversation (LLMContextStrategy, LLMContextView): none, or a list of layers
      # (stale, forget; "|"-separated or a YAML list); forget (the model's forget_outputs) is experimental.
      # models.<key>.llm_context_strategy and hosts.<name>.llm_context_strategy come first.
      Entry.new(key: "llm_context.strategy",     yaml_path: %w[llm_context strategy],     type: :string, default: "none",           expose: %i[env config], lifecycle: :next_matching_turn_display_poll_write),
      # When a layer's edits reach the prompt (LLMContextApply): payoff, next_request, turn_end or hard_edge;
      # models.<key>.llm_context_apply and hosts.<name>.llm_context_apply come first.
      Entry.new(key: "llm_context.apply",        yaml_path: %w[llm_context apply],        type: :string, default: "payoff",         expose: %i[env config], lifecycle: :next_matching_turn_display_poll_write),
      # Whether an edit or write of a file makes its earlier reads stale too (opt-in, experimental).
      Entry.new(key: "llm_context.stale_edits",  yaml_path: %w[llm_context stale_edits],  type: :bool,   default: false,            expose: %i[env config], lifecycle: :next_matching_turn_display_poll_write),
      # The steps (tool batches) back whose edited files' reads stale never stubs.
      Entry.new(key: "llm_context.protect_steps", yaml_path: %w[llm_context protect_steps], type: :integer, default: 3,             expose: %i[env config], lifecycle: :next_matching_turn_display_poll_write),
      # A soft context budget in tokens (64000, 64k; 4k to 10M): the context status bands (and the forget layer's
      # offers) count against it instead of the window; unset, 0 or off: off. models.<key>.llm_context_budget_tokens
      # and hosts.<name>.llm_context_budget_tokens come first. Kept as written: LLMContextStrategy.parse_budget reads it.
      Entry.new(key: "llm_context.budget_tokens", yaml_path: %w[llm_context budget_tokens], type: :string, default: nil,           expose: %i[env config], lifecycle: :next_matching_turn_display_poll_write),
      # The policy sentence forget_outputs' description carries (the forget layer); blank: none.
      Entry.new(key: "llm_context.policy",       yaml_path: %w[llm_context policy],       type: :string, default: DEFAULT_LLM_CONTEXT_POLICY, expose: %i[env config], lifecycle: :worker_start),

      # How much models think, parsed by Thinking
      # (a :string, since YAML reads an unquoted off as false). The CLI flag
      # is bin/chi's own --thinking; models: and hosts: entries rank below
      # the flag and the env, above config.yml's value.
      Entry.new(key: "thinking.level",           yaml_path: %w[thinking level],           type: :string, default: "default",       expose: %i[env config], lifecycle: :next_turn_start),
      # Which of its reasoning a chat host's model gets back (ReasoningHistory):
      # the environment only, for A/B runs; models: and hosts: entries are
      # the config surface.
      Entry.new(key: "reasoning_history",        yaml_path: %w[reasoning_history],        type: :string, default: nil,              expose: %i[env]),

      # The toolkit a new session is stored on (Toolkit.configured): the tools
      # its prompts declare; child: a delegate child's. A blank value is the
      # default here too. toolkit.kits (the user's own) is read by Toolkit.kits.
      Entry.new(key: "toolkit.default",          yaml_path: %w[toolkit default],          type: :string, default: "lean",           expose: %i[env config], lifecycle: :session_creation),
      Entry.new(key: "toolkit.child",            yaml_path: %w[toolkit child],            type: :string, default: "child",          expose: %i[env config], lifecycle: :session_creation),
      # Toolkit suggestion (ToolkitSuggest): off; audit (logs, never blocks or changes a session); on (the first eligible
      # turn waits up to system_one.timeout_ms and may start on the suggested kit).
      Entry.new(key: "toolkit.suggest.mode",     yaml_path: %w[toolkit suggest mode],     type: :enum,   default: "off", expose: %i[config], enum_values: %w[off audit on], lifecycle: :worker_start),
      Entry.new(key: "toolkit.suggest.threshold", yaml_path: %w[toolkit suggest threshold], type: :float, default: 0.5, expose: %i[config], lifecycle: :worker_start),
      Entry.new(key: "toolkit.suggest.defer_turns", yaml_path: %w[toolkit suggest defer_turns], type: :integer, default: 3, expose: %i[config], lifecycle: :worker_start),
      Entry.new(key: "toolkit.suggest.defer_tokens", yaml_path: %w[toolkit suggest defer_tokens], type: :integer, default: 5000, expose: %i[config], lifecycle: :worker_start),

      Entry.new(key: "default.max_tokens",       yaml_path: %w[default max_tokens],       type: :integer, default: nil,              expose: %i[env config cli], lifecycle: :next_matching_use),
      Entry.new(key: "max_tool_output_chars",    yaml_path: %w[max_tool_output_chars],    type: :integer, default: 10_000,          expose: %i[env config cli], lifecycle: :next_matching_use),

      # The turn-end warm-up (PromptWarmup): auto prefills the next turn's
      # prompt on a local llama.cpp host while the user reads; off never
      # does. A :string, since YAML reads an unquoted off as false.
      Entry.new(key: "cache.warmup",             yaml_path: %w[cache warmup],             type: :string, default: "auto",           expose: %i[env config], lifecycle: :next_request_or_turn_end),
      # How long Anthropic keeps a cache breakpoint (PromptCache): 5m, or
      # 1h for long reading gaps (a 1h write costs 2x the input price, a 5m
      # one 1.25x, so it's opt-in).
      Entry.new(key: "cache.ttl",                yaml_path: %w[cache ttl],                type: :string, default: "5m",             expose: %i[env config], lifecycle: :next_request_or_turn_end),
      # session sends the session id as `prompt_cache_key` to OpenAI's API
      # and OpenRouter (OpenAIChat), which route and cache by it; off sends
      # none. A :string, since YAML reads an unquoted off as false.
      Entry.new(key: "cache.key",                yaml_path: %w[cache key],                type: :string, default: "off",            expose: %i[env config], lifecycle: :next_request_or_turn_end),

      Entry.new(key: "retry.max",                yaml_path: %w[retry max],                type: :integer, default: 5,               expose: %i[env config cli], lifecycle: :worker_start),
      Entry.new(key: "retry.base_delay",         yaml_path: %w[retry base_delay],         type: :float,   default: 0.5,             expose: %i[env config cli], lifecycle: :worker_start),
      Entry.new(key: "retry.max_delay",          yaml_path: %w[retry max_delay],          type: :float,   default: 8.0,             expose: %i[env config cli], lifecycle: :worker_start),
      # Asks again in the same turn after an empty answer (EmptyAnswerRetry);
      # 0 = off, capped at 3. No CLI flag: workers get no CLI args.
      Entry.new(key: "retry.empty_answer",       yaml_path: %w[retry empty_answer],       type: :integer, default: 1,               expose: %i[env config], lifecycle: :next_empty_answer_retry),
      # Seconds a generation must have streamed only thinking before a message
      # for the running turn (the user's, chi send's, a parent agent's) cuts
      # it (Engine#cut_for_steer); 0 = never. hosts.<name>.steer_cut_after and
      # models.<key>.steer_cut_after win. No CLI flag: workers get no CLI args.
      Entry.new(key: "steer.cut_after",          yaml_path: %w[steer cut_after],          type: :integer, default: 20,              expose: %i[env config], lifecycle: :next_matching_turn_display_poll_write),
      # A turn's step limit: model ↔ tool rounds before it stops and offers to continue (IterationLimit); integer ≥ 1.
      # --no-interrupt turns get max(1000, this). No CLI flag: --no-interrupt is the flag.
      Entry.new(key: "turn.max_iterations",      yaml_path: %w[turn max_iterations],      type: :integer, default: 300,             expose: %i[env config], lifecycle: :next_turn_start),
      # What `chi update` touches; its --no-gem/--no-bundles/--no-desktop turn one off for a run.
      Entry.new(key: "update.gem",               yaml_path: %w[update gem],               type: :bool,    default: true,            expose: %i[env config], lifecycle: :next_update),
      Entry.new(key: "update.bundles",           yaml_path: %w[update bundles],           type: :bool,    default: true,            expose: %i[env config], lifecycle: :next_update),
      Entry.new(key: "update.desktop",           yaml_path: %w[update desktop],           type: :bool,    default: true,            expose: %i[env config], lifecycle: :next_update),
      Entry.new(key: "update.notify",            yaml_path: %w[update notify],            type: :enum,    default: "on",             expose: %i[env config], enum_values: %w[on off], lifecycle: :web_start),
      # Unattended installs (chi web, Web::AutoUpdate): install: the release the checker found, once no turn runs anywhere;
      # update.restart then says whether idle workers and chi web restart onto it (idle) or it waits for the owner (never).
      Entry.new(key: "update.auto",              yaml_path: %w[update auto],              type: :enum,    default: "off",            expose: %i[env config], enum_values: %w[off install], lifecycle: :web_start),
      Entry.new(key: "update.restart",           yaml_path: %w[update restart],           type: :enum,    default: "idle",           expose: %i[env config], enum_values: %w[idle never], lifecycle: :web_start),
      Entry.new(key: "update.check_hours",       yaml_path: %w[update check_hours],       type: :integer, default: 24,               expose: %i[env config], lifecycle: :web_start,
                check: ->(value) { "at least 1" unless value >= 1 }),
      Entry.new(key: "update.min_age_hours",     yaml_path: %w[update min_age_hours],     type: :integer, default: 24,               expose: %i[env config], lifecycle: :web_start,
                check: ->(value) { "at least 0" unless value >= 0 }),
      # The desktop helper's kitty targets (the desktop bundle's macos.rb bakes them into its launch file): listen_on copied from kitty.conf (unset = none),
      # the kitty binary, and the foreground programs listed, "|"-separated (a YAML list works too; "*" = every window).
      # listen_on and binary are also read live by a worker's Panes (/claude show, the sessions here list).
      Entry.new(key: "kitty.listen_on",          yaml_path: %w[kitty listen_on],          type: :string, default: nil,              expose: %i[env config], lifecycle: :next_pane_lookup),
      Entry.new(key: "kitty.binary",             yaml_path: %w[kitty binary],             type: :string, default: "/Applications/kitty.app/Contents/MacOS/kitty", expose: %i[env config], lifecycle: :next_pane_lookup),
      Entry.new(key: "kitty.agents",             yaml_path: %w[kitty agents],             type: :string, default: DESKTOP_AGENTS,   expose: %i[env config], lifecycle: :desktop_update),
      # Its tmux targets (the same): off until enabled; the tmux binary (unset = the tmux on
      # chi's PATH when the launch file is written) and the foreground programs listed, as kitty.agents.
      Entry.new(key: "tmux.enabled",             yaml_path: %w[tmux enabled],             type: :bool,   default: false,            expose: %i[env config], lifecycle: :desktop_update),
      Entry.new(key: "tmux.binary",              yaml_path: %w[tmux binary],              type: :string, default: nil,              expose: %i[env config], lifecycle: :desktop_update),
      Entry.new(key: "tmux.agents",              yaml_path: %w[tmux agents],              type: :string, default: DESKTOP_AGENTS,   expose: %i[env config], lifecycle: :desktop_update),

      Entry.new(key: "read.truncate_at_bytes",        yaml_path: %w[read truncate_at_bytes],        type: :integer, default: 65_536,   expose: %i[env config cli], lifecycle: :next_matching_use),
      Entry.new(key: "read.preview_bytes",            yaml_path: %w[read preview_bytes],            type: :integer, default: 12_288,   expose: %i[env config cli], lifecycle: :next_matching_use),
      Entry.new(key: "read.hard_max_bytes",           yaml_path: %w[read hard_max_bytes],           type: :integer, default: 2_097_152, expose: %i[env config cli], lifecycle: :next_matching_use),
      Entry.new(key: "read.telemetry_threshold_pct",  yaml_path: %w[read telemetry_threshold_pct],  type: :integer, default: 80,       expose: %i[env config cli], lifecycle: :next_matching_use),

      Entry.new(key: "execute.truncate_at_bytes",       yaml_path: %w[execute truncate_at_bytes],       type: :integer, default: 65_536, expose: %i[env config cli], lifecycle: :next_matching_use),
      Entry.new(key: "execute.preview_bytes",           yaml_path: %w[execute preview_bytes],           type: :integer, default: 12_288, expose: %i[env config cli], lifecycle: :next_matching_use),
      # The head an execute result over max_tool_output_chars keeps (ToolOutputCut): at most this, and a quarter of
      # the room; the tail gets the rest.
      Entry.new(key: "execute.cut_head_chars",          yaml_path: %w[execute cut_head_chars],          type: :integer, default: 1000,   expose: %i[env config cli], lifecycle: :next_matching_use),
      Entry.new(key: "execute.telemetry_threshold_pct", yaml_path: %w[execute telemetry_threshold_pct], type: :integer, default: 80,     expose: %i[env config cli], lifecycle: :next_matching_use),
      # Seconds one execute command may run before execute.on_timeout applies (Tools::Execute::TIMEOUT_SEC).
      Entry.new(key: "execute.timeout_sec",             yaml_path: %w[execute timeout_sec],             type: :integer, default: 120,    expose: %i[env config cli], lifecycle: :next_matching_use),
      # What happens to a command still running at that limit (Tools::Execute::ON_TIMEOUT): task hands it over as a
      # background task (task_wait waits for it), kill stops it.
      Entry.new(key: "execute.on_timeout",              yaml_path: %w[execute on_timeout],              type: :enum,    default: "task", expose: %i[env config cli], enum_values: %w[task kill], lifecycle: :next_matching_use),
      # Whether execute declares its optional description parameter (a few model-written words, a tool row's title).
      Entry.new(key: "execute.description",             yaml_path: %w[execute description],             type: :bool,    default: true,   expose: %i[env config], lifecycle: :worker_start),

      # A call_tool of a tool the turn declares (Tools::ToolIndex#unwrap): forward runs it as the direct call (no
      # via:, the same gate), reject answers "X is declared; call it directly".
      Entry.new(key: "tools.call_tool_declared",        yaml_path: %w[tools call_tool_declared],        type: :enum,    default: "forward", expose: %i[env config], enum_values: %w[forward reject], lifecycle: :next_matching_use),

      Entry.new(key: "web.port",                 yaml_path: %w[web port],                 type: :integer, default: 4567,            expose: %i[env config cli], lifecycle: :web_start),
      Entry.new(key: "web.host",                 yaml_path: %w[web host],                 type: :string, default: "127.0.0.1",     expose: %i[env config cli], lifecycle: :web_start),
      Entry.new(key: "web.markdown",             yaml_path: %w[web markdown],             type: :bool,    default: false,           expose: %i[env config cli], lifecycle: :web_start),
      # The stage view's working set (files, memories and URLs the turn brought into context): a rail in the stage, a
      # footprint under each finished turn and a "set N" chip in place of the mem chip; ?working_set=1|0 overrides it per page load.
      Entry.new(key: "web.working_set",          yaml_path: %w[web working_set],          type: :bool,    default: true,            expose: %i[env config cli], lifecycle: :web_start),
      # Every session's stage starts folded to its status row in chi web (a session folded or unfolded by hand keeps
      # its own, per browser: session_prefs.js); participants' pages too.
      Entry.new(key: "web.stage_collapsed",      yaml_path: %w[web stage_collapsed],      type: :bool,    default: false,           expose: %i[env config cli], lifecycle: :web_start),
      # Opt-in: the page checks each finished turn against a reload of it (one full read per turn end) and chi web logs
      # reload_checked, with reload_mismatch and the kinds that differed (counts only, no content).
      Entry.new(key: "web.reload_check",         yaml_path: %w[web reload_check],         type: :bool,    default: false,           expose: %i[env config cli], lifecycle: :web_start),
      # auto: a block the owner's page can't draw in the newest answer (a chi-ui picks, a bundle's diagram) is asked
      # for again once, on the side, and the answer patched (docs/internals/block-renderers.md); off: it stays source.
      Entry.new(key: "web.block_fix",            yaml_path: %w[web block_fix],            type: :enum,    default: "auto",          expose: %i[env config], enum_values: %w[auto off], lifecycle: :web_start),
      # Quick replies next to Annotate in the page's selection bubble, "|"-separated (a YAML list works too); "" leaves only Annotate.
      Entry.new(key: "web.annotate_presets",     yaml_path: %w[web annotate_presets],     type: :string, default: "Agreed|Could you please elaborate?", expose: %i[env config cli], lifecycle: :web_start),
      # The bundles' buttons on an answer to leave out (Web::MessageActionRows): a bundle (btw), one button (btw/aside) or
      # all, "|"-separated (a YAML list works too). Read when the page reads the session bar.
      Entry.new(key: "web.hidden_message_actions", yaml_path: %w[web hidden_message_actions], type: :string, default: "", expose: %i[env config], lifecycle: :next_matching_turn_display_poll_write),
      # What a file ref (a tool row's file, a diff line) opens on this machine: a preset (vscode, vscode-insiders, cursor, zed, none) or a URL template with {path} and an optional {line} (Web::Editor).
      Entry.new(key: "web.editor",               yaml_path: %w[web editor],               type: :string, default: "vscode",        expose: %i[env config cli], lifecycle: :web_start),
      # The folder chi web starts in (Web::StartDir): its bare page shows that folder's project, and a new session
      # without a folder (the all view's) starts there. Unset: the folder chi web runs in. chi web --start-dir wins.
      Entry.new(key: "web.start_dir",            yaml_path: %w[web start_dir],            type: :string, default: nil,             expose: %i[env config], lifecycle: :web_start),
      # The folder a thin client's one-call create (POST /api/sessions with reply_for, timeout or request_id) starts
      # in when it names no dir (Web::AskCreate; ~ and home-relative work). Unset: web.start_dir's. Read per create.
      Entry.new(key: "web.ask_dir",              yaml_path: %w[web ask_dir],              type: :string, default: nil,             expose: %i[env config], lifecycle: :session_creation),
      # Participants (chi share): a new grant's lifetime (Nh or Nd, 1h to 30d), and what a grant without its own
      # takes: its spending cap in dollars ($0 to $1000) and how many of its turns may wait (0 to 20). Read when used.
      Entry.new(key: "web.participants.expires", yaml_path: %w[web participants expires], type: :string, default: "7d", expose: %i[env config], lifecycle: :next_matching_turn_display_poll_write),
      Entry.new(key: "web.participants.cap",     yaml_path: %w[web participants cap],     type: :float,  default: 2.0,  expose: %i[env config], lifecycle: :next_matching_turn_display_poll_write),
      Entry.new(key: "web.participants.queue",   yaml_path: %w[web participants queue],   type: :integer, default: 3,   expose: %i[env config], lifecycle: :next_matching_turn_display_poll_write),
      # chi web behind an auth proxy (Web::PublicUrl, docs/configuration.md "Behind an auth proxy").
      Entry.new(key: "web.public_url",           yaml_path: %w[web public_url],           type: :string, default: nil,  expose: %i[env config], lifecycle: :web_start),
      Entry.new(key: "web.proxy.identity_header", yaml_path: %w[web proxy identity_header], type: :string, default: nil, expose: %i[env config], lifecycle: :web_start),
      Entry.new(key: "web.proxy.owner",          yaml_path: %w[web proxy owner],          type: :string, default: nil,  expose: %i[env config], lifecycle: :web_start),
      # Phone notifications (Web::Push, docs/configuration.md "Phone notifications (Web Push)"): on with an https
      # public URL once a device turned the bell on; contact is the VAPID sub (a mailto: or https URL; nil: the public origin).
      Entry.new(key: "web.push.enabled",         yaml_path: %w[web push enabled],         type: :bool,   default: true, expose: %i[env config], lifecycle: :web_start),
      Entry.new(key: "web.push.contact",         yaml_path: %w[web push contact],         type: :string, default: nil,  expose: %i[env config], lifecycle: :web_start),

      Entry.new(key: "no_interrupt",             yaml_path: %w[no_interrupt],             type: :bool,   default: false,            expose: %i[env config cli], lifecycle: :next_cli_run),
      Entry.new(key: "no_default_input",         yaml_path: %w[no_default_input],         type: :bool,   default: false,            expose: %i[env config cli], lifecycle: :next_cli_run),

      # env+config only
      Entry.new(key: "default.input",            yaml_path: %w[default input],            type: :string, default: nil,              expose: %i[env config], lifecycle: :next_cli_run),
      Entry.new(key: "history.file",             yaml_path: %w[history file],             type: :string, default: nil,              expose: %i[env config], lifecycle: :next_history_access),
      Entry.new(key: "skip_agents_md",           yaml_path: %w[skip_agents_md],           type: :bool,   default: false,            expose: %i[env config], lifecycle: :prompt_rebuild)
    ].each(&:freeze).freeze

    # Top-level maps and lists read by their own code, whose entry names and
    # contents are the user's: ConfigFile.model_aliases / preloaded_memories /
    # appended_prompt_files, Hooks::Loader, ConfigFile.bundle_settings.
    FREE_FORM_MAPS = %w[model_aliases hooks bundles memories append_system_prompt].freeze
    # Maps of named entries and the keys an entry may hold
    # (HostConfig.all, ModelSettings.all).
    MAP_ENTRY_KEYS = {
      "hosts" => %w[host port url api api_key_env auth dialect profile first_token_timeout stream_idle_timeout vision sampling thinking
                    reasoning_history enabled remote window_tokens steer_cut_after llm_context_strategy llm_context_apply llm_context_budget_tokens control_tokens models].freeze,
      "models" => %w[profile vision sampling thinking reasoning_history window_tokens steer_cut_after llm_context_strategy llm_context_apply
                     llm_context_budget_tokens].freeze,
      # A thin client's reply_for names (ReplyFor.names; values checked when an ask names one).
      "surfaces" => %w[formatting room choices detail].freeze
    }.freeze
    # The keys a hosts.<name>.models entry may hold (HostModel.parse_map).
    HOST_MODEL_KEYS = %w[price served].freeze
    # The keys a hosts.<name>.models.<id>.price may hold (ModelPrice.parse).
    MODEL_PRICE_KEYS = %w[input cache_read cache_write output].freeze
    # Section keys beyond the registry's: guardrails' YAML rules (Engine#guardrail_rules).
    # And toolkit's kits (Toolkit.kits), bundles' judgments' settings (SystemOne::JudgmentSettings) and Config::OnDemand's.
    SECTION_EXTRA_KEYS = { "guardrails" => %w[rules disable].freeze, "toolkit" => %w[kits].freeze, "system_one" => %w[judgments].freeze,
                           "bundle" => %w[on_demand].freeze }.freeze

    # guardrails.system_one's keys that moved to system_one (SystemOne::Client.from_config).
    SYSTEM_ONE_MOVED_KEYS = %w[host model timeout_ms].freeze
    # What a system_one.judgments entry may hold. Core's judgments take none (RESERVED_JUDGMENTS).
    JUDGMENT_ENTRY_KEYS = %w[mode host model].freeze
    JUDGMENT_MODES = %w[off audit on].freeze
    # Names core keeps, as a judgment's first word: a bundle can't declare one and
    # system_one.judgments can't set one (one judge for all of core; an approvals'
    # judge of its own would only start its own clean record).
    RESERVED_JUDGMENTS = %w[approvals context guardrails objectives toolkit].freeze

    # What a :bool value reads as (Config.coerce!), YAML 1.1's words and 1/0.
    BOOL_WORDS = { "1" => true, "true" => true, "yes" => true, "on" => true,
                   "0" => false, "false" => false, "no" => false, "off" => false }.freeze
    # The word an :enum takes for a boolean (an unquoted on/off is one in YAML 1.1).
    BOOL_ENUM_WORDS = { true => "on", false => "off" }.freeze

    # Fast lookup maps
    BY_KEY = ENTRIES.each_with_object({}) { |e, h| h[e.key] = e }.freeze

    class << self
      # The +candidates+ within edit distance 2 of +probe+, closest first
      # (the "did you mean" of an unknown key or host).
      def near_names(probe, candidates)
        candidates.uniq.map { |c| [levenshtein(probe, c), c] }.select { |d, _| d <= 2 }.sort.map(&:last)
      end

      def find_by_key(key)
        BY_KEY[key.to_s]
      end

      def cli_entries
        ENTRIES.select(&:cli_exposed?)
      end

      # The entries a session may set for itself (Entry#session?).
      def session_entries
        ENTRIES.select(&:session?)
      end

      # +raw+ as +entry+'s type, strictly: a value of another shape raises.
      # :string as given (a YAML list joined with |), :integer, :float,
      # :bool (true/yes/on/1, false/no/off/0/""), :enum in its canonical
      # case (an unquoted on/off, which YAML 1.1 reads as a boolean, is the
      # word when the entry has it); nil for nil, and for a blank value of any
      # other type than :string and :bool. #coerce is its lenient twin
      # (config.yml, env).
      # @raise [SessionConfig::Error] "KEY takes WHAT, not RAW"
      def coerce!(entry, raw)
        return nil if raw.nil?
        # A YAML list for a "|"-separated setting (web.annotate_presets).
        # As given, trailing spaces included ("Please ").
        return raw.is_a?(Array) ? raw.join("|") : raw.to_s if entry.type == :string

        str = raw.to_s.strip
        return false if entry.type == :bool && str.empty?
        return nil if str.empty?

        value = case entry.type
                when :integer then Integer(str, exception: false)
                when :float then Float(str, exception: false)
                when :bool then BOOL_WORDS[str.downcase]
                when :enum then enum_word(entry, raw, str)
                else str
                end
        raise SessionConfig::Error, "#{entry.key} takes #{takes(entry)}, not #{raw.to_s.inspect}" if value.nil?

        value
      end

      # A value of +entry+'s enum, as written. YAML 1.1 reads an unquoted
      # on/off/yes/no as a boolean, so `mode: on` reaches the enum branch as
      # true: it is the entry's "on"/"off" when the entry has that word, and
      # still invalid when it doesn't.
      def enum_word(entry, raw, str)
        found = entry.enum_values.find { |v| v.downcase == str.downcase }
        return found if found

        word = BOOL_ENUM_WORDS[raw]
        word && entry.enum_values.include?(word) ? word : nil
      end

      # A system_one.judgments entry's mode as written, nil for one it can't
      # be: an unquoted on/off is a boolean there too.
      # @return [String, nil]
      def judgment_mode(raw)
        word = BOOL_ENUM_WORDS.fetch(raw) { raw.to_s.strip.downcase }
        word if JUDGMENT_MODES.include?(word)
      end

      # What +entry+'s type takes, as a refusal names it.
      def takes(entry)
        case entry.type
        when :integer then "an integer"
        when :float then "a number"
        when :bool then "true or false"
        when :enum then "#{entry.enum_values[0..-2].join(", ")} or #{entry.enum_values.last}"
        else "text"
        end
      end

      # +raw+ as +entry+'s type (#coerce!), leniently: a value of another
      # shape warns and falls back (the default; false for a bool; an
      # enum's or an integer's +invalid+ when it has one).
      def coerce(entry, raw)
        coerce!(entry, raw)
      rescue SessionConfig::Error
        case entry.type
        when :integer
          Log.warn(:config, "invalid_value", echo: "Warning: invalid integer for #{entry.key} (#{entry.env_key}): #{raw.inspect} — using #{entry.invalid || "default"}", key: entry.key)
          entry.invalid || entry.default
        when :float
          Log.warn(:config, "invalid_value", echo: "Warning: invalid float for #{entry.key}: #{raw.inspect}", key: entry.key)
          entry.default
        when :bool
          Log.warn(:config, "invalid_value", echo: "Warning: invalid bool for #{entry.key}: #{raw.inspect} — treating as false", key: entry.key)
          false
        else
          using = entry.invalid ? "using #{entry.invalid}" : "using default"
          Log.warn(:config, "invalid_value", echo: "Warning: invalid value for #{entry.key}: #{raw.inspect} (allowed: #{entry.enum_values.join(", ")}) — #{using}", key: entry.key)
          entry.invalid || entry.default
        end
      end

      # Resolve value with precedence: cli > env > file > default
      # file_data: parsed YAML hash (or nil)
      # env: hash-like (ENV)
      # cli_overrides: { "key" => raw_or_coerced }
      def resolve(key, file_data: nil, env: ENV, cli_overrides: {})
        resolve_with_origin(key, file_data: file_data, env: env, cli_overrides: cli_overrides).first
      end

      # Same as #resolve, plus the layer the value came from:
      # :session, :cli, :env, :file or :default. +session+ is a session's
      # own values (SessionConfig::Settings#core, typed): a session-settable
      # key's value there goes first, over the CLI (a worker gets its CLI
      # as env, and the session's value was given for this session).
      def resolve_with_origin(key, file_data: nil, env: ENV, cli_overrides: {}, session: nil)
        entry = find_by_key(key)
        raise ArgumentError, "unknown config key: #{key}" unless entry
        return [session[entry.key], :session] if entry.session? && session&.key?(entry.key)

        # CLI wins
        if cli_overrides.key?(entry.key)
          raw = cli_overrides[entry.key]
          # cli_overrides may already be coerced; detect by type
          return [raw, :cli] if already_coerced?(entry, raw)

          return [coerce(entry, raw), :cli]
        end
        if cli_overrides.key?(entry.cli_flag)
          return [coerce(entry, cli_overrides[entry.cli_flag]), :cli]
        end

        # ENV
        if entry.env_exposed?
          env_val = env[entry.env_key] if env.key?(entry.env_key)
          unless env_val.nil? || env_val.to_s.strip.empty?
            return [coerce(entry, env_val), :env]
          end
        end

        # File
        if entry.config_exposed? && file_data.is_a?(Hash)
          file_val = lookup_yaml(file_data, entry.yaml_path)
          unless file_val.nil?
            return [coerce(entry, file_val), :file]
          end
        end

        [entry.default, :default]
      end

      def already_coerced?(entry, val)
        case entry.type
        when :bool then [true, false].include?(val)
        when :integer then val.is_a?(Integer)
        when :float then val.is_a?(Float) || val.is_a?(Integer)
        when :enum then entry.enum_values.include?(val)
        else false
        end
      end

      # Lookup yaml_path in nested hash, accepting snake leaf, kebab alias and
      # entry-specific yaml_aliases.
      def lookup_yaml(data, yaml_path)
        entry = ENTRIES.find { |e| e.yaml_path == yaml_path }
        lookup_nested(data, yaml_path, entry)
      end

      # The nested key's value for +yaml_path+, or nil.
      def lookup_nested(data, yaml_path, entry = nil)
        cur = data
        yaml_path.each_with_index do |seg, idx|
          return nil unless cur.is_a?(Hash)

          last = idx == yaml_path.size - 1
          if last
            candidates = [seg, seg.to_sym]
            kebab = seg.tr("_", "-")
            candidates.push(kebab, kebab.to_sym)
            Array(entry && entry.yaml_aliases).each do |alias_leaf|
              candidates.push(alias_leaf, alias_leaf.to_sym)
            end
            candidates.each do |candidate|
              return cur[candidate] if cur.key?(candidate)
            end
            return nil
          else
            # section: strict lower alnum, but accept case-insensitive
            nxt = cur[seg] || cur[seg.to_sym]
            # also try kebab alias for section (should not exist per spec, but be lenient)
            nxt ||= cur[seg.tr("_", "-")] || cur[seg.tr("_", "-").to_sym]
            return nil if nxt.nil?

            cur = nxt
          end
        end
        nil
      end

      # Build a merged snapshot hash for all entries
      def snapshot(file_data: nil, env: ENV, cli_overrides: {})
        ENTRIES.each_with_object({}) do |entry, h|
          h[entry.key] = resolve(entry.key, file_data: file_data, env: env, cli_overrides: cli_overrides)
        end
      end

      # Set this process's CLI settings (bin/chi, after it parsed the flags).
      # Nothing is cached: #get resolves every call, reading config.yml
      # again when it changed.
      def reload!(cli_overrides: {})
        @cli_overrides = cli_overrides.dup
      ensure
        # The log resolves its file and level from here.
        Samagotchi::Log.invalidate! if defined?(Samagotchi::Log)
      end

      def cli_overrides
        @cli_overrides ||= {}
      end

      # This process's CLI settings as the env a spawned worker takes them
      # from ({"SAMAGOTCHI_..." => "value"}): a worker gets no CLI args, and
      # reads everything else from ENV and config.yml itself.
      def cli_env
        cli_overrides.each_with_object({}) do |(key, value), env|
          entry = find_by_key(key) || ENTRIES.find { |e| e.cli_flag == key.to_s }
          next unless entry&.env_exposed? && !value.nil?

          env[entry.env_key] = value.to_s
        end
      end

      # The live value of +key+; +session+ as #resolve_with_origin takes it.
      def get(key, session: nil)
        get_with_origin(key, session: session).first
      end

      # default.max_tokens: the most tokens one generation may produce, or
      # nil when unset or not positive (the server's own limit).
      def max_tokens
        value = get("default.max_tokens").to_i
        value if value.positive?
      end

      # A timeout setting (server.open_timeout, server.read_timeout) in
      # seconds, +given+ (a caller's own value) first; one that isn't
      # positive (0, a word) is the key's default, on every kind of host.
      def positive_seconds(key, given = nil)
        value = (given.nil? ? get(key) : given).to_i
        value.positive? ? value : find_by_key(key).default
      rescue StandardError
        find_by_key(key)&.default
      end

      # [value, origin] for the live value #get returns; origin is one of
      # :session, :cli, :env, :file, :default.
      def get_with_origin(key, session: nil)
        entry = find_by_key(key)
        raise ArgumentError, "unknown config key: #{key}" unless entry

        # Live resolve so ENV changes (as in specs) are reflected without explicit reload
        # Use current ENV and file (via ConfigFile's cached reader), plus any CLI
        # overrides captured via reload!
        path = Samagotchi::ConfigFile.global_path rescue nil # degrade-ok: Config↔Log: Log resolves its file and level through Config
        file_data = Samagotchi::ConfigFile.read_yaml(path: path) if path
        resolve_with_origin(entry.key, file_data: file_data, env: ENV, cli_overrides: cli_overrides, session: session)
      end

      # Problems with the keys of a parsed config.yml, one message per key the
      # code doesn't read (with a "did you mean" when a known key is close).
      # Every config-exposed entry in ENTRIES is known as written; names under
      # the maps are the user's, and host/model entries may hold the keys
      # their readers take.
      def validate_yaml_sections(data)
        return [] unless data.is_a?(Hash)

        data.flat_map do |key, value|
          key = key.to_s
          if FREE_FORM_MAPS.include?(key)
            []
          elsif MAP_ENTRY_KEYS.key?(key)
            map_entry_problems(key, value)
          elsif key == "bundle"
            OnDemand.problems(value)
          elsif value.is_a?(Hash) && (known_sections.include?(key) || ENTRIES.any? { |e| e.yaml_path.size > 1 && e.section == key })
            value.flat_map { |leaf, inner| leaf_problems("#{key}.#{leaf}", inner) }
          elsif known_sections.include?(key)
            # An all-commented section is nil; recap: false turns recaps off.
            value.nil? || (key == "recap" && value == false) ? [] : ["config: '#{key}' must be a mapping of settings; ignored"]
          else
            [key_problem(key)].compact
          end
        end + model_ref_problems(data)
      end

      # A section's leaf: a key the registry knows, or a mapping of a
      # third level (web.participants.cap) whose keys it knows.
      def leaf_problems(path, value)
        return judgment_problems(value) if path == "system_one.judgments"
        return hidden_actions_problems(value) if path == "web.hidden_message_actions"

        if value.is_a?(Hash) && ENTRIES.any? { |e| e.key.start_with?("#{path}.") }
          value.keys.filter_map { |leaf| key_problem("#{path}.#{leaf}") }
        else
          [key_problem(path)].compact
        end
      end

      # web.hidden_message_actions given as something no name can be read from.
      def hidden_actions_problems(value)
        return [] if value.nil? || value.is_a?(String) || (value.is_a?(Array) && value.all?(String))

        ["config: 'web.hidden_message_actions' must be a list of bundles (btw), buttons (btw/aside) or all; it hides nothing"]
      end

      # system_one.judgments' entries: a map entry bypasses the registry, so
      # its keys and mode are checked here (an unquoted on/off is a boolean).
      # An undeclared name can only be told once the plugins have loaded
      # (SystemOne::Judgments#warn_undeclared).
      def judgment_problems(value)
        return value.nil? ? [] : ["config: 'system_one.judgments' must be a mapping of judgments; ignored"] unless value.is_a?(Hash)

        value.flat_map do |name, entry|
          where = "system_one.judgments.#{name}"
          if RESERVED_JUDGMENTS.include?(name.to_s.split(".").first)
            next ["config: #{where}: core's judgments take no settings of their own; ignored (see docs/system-one.md)"]
          end
          next ["config: #{where} must be a mapping of #{JUDGMENT_ENTRY_KEYS.join(", ")}; ignored"] unless entry.is_a?(Hash)

          unknown = (entry.keys.map(&:to_s) - JUDGMENT_ENTRY_KEYS).map do |k|
            unknown_key_message("#{where}.#{k}", k, JUDGMENT_ENTRY_KEYS, prefix: "#{where}.")
          end
          mode = entry.key?("mode") && judgment_mode(entry["mode"]).nil? ? ["config: #{where}.mode must be off, audit or on; it is off"] : []
          text = %w[host model].reject { |k| entry[k].nil? || entry[k].is_a?(String) }.map { |k| "config: #{where}.#{k} must be text" }
          unknown + mode + text
        end
      end

      # What a model ref in config.yml won't do as written: an alias whose
      # target is another alias (aliases apply once, ModelRef), a ref that
      # starts with "<host>/" (only ':' names a host).
      def model_ref_problems(data)
        hosts = data["hosts"].is_a?(Hash) ? data["hosts"] : {}
        aliases = data["model_aliases"].is_a?(Hash) ? data["model_aliases"] : {}
        default = data["default"]["model"] if data["default"].is_a?(Hash)
        refs = [["default.model", default], *aliases.map { |name, target| ["model_aliases.#{name}", target] }]
        slash = refs.filter_map { |where, ref| host_slash_problem(where, ref, hosts) }
        names = aliases.keys.map { |k| k.to_s.strip.downcase }
        chains = aliases.filter_map do |name, target|
          _, inner = ModelRef.split(target, hosts: hosts)
          next unless names.include?(inner.downcase)

          "config: model_aliases.#{name} points to the alias '#{inner}'; aliases don't chain, so '#{inner}' is sent as written"
        end
        served = aliases.keys.select { |name| name.to_s.strip.casecmp?(ConfigFile::SERVED_WORD) }.map do |name|
          "config: model_aliases.#{name}: `served` is reserved (the model a host serves now); alias ignored"
        end
        slash + chains + served + hosts.keys.filter_map { |name| family_host_problem(name.to_s) }
      end

      # Model families whose ids carry a ':' tag on Ollama and friends
      # (qwen3:8b, llama3.1:70b): a host named like one takes those refs.
      MODEL_FAMILY_HOST_RE = /\A(?:qwen|llama|codellama|gemma|mistral|mixtral|deepseek|phi|granite|starcoder|smollm|olmo)[\d.]*\z/i

      def family_host_problem(name)
        return nil unless name.match?(MODEL_FAMILY_HOST_RE)

        "config: hosts.#{name} is named like a model family: a ref such as '#{name}:8b' (an Ollama tag) " \
          "goes to host #{name} as '8b'; rename the host if you use such ids"
      end

      def host_slash_problem(where, ref, hosts)
        prefix, rest = ref.to_s.strip.split("/", 2)
        return nil if rest.to_s.empty? || !hosts.keys.map { |k| k.to_s.downcase }.include?(prefix.downcase)

        "config: #{where} '#{ref}' starts with the host '#{prefix}' and '/': only ':' names a host now (#{prefix}:#{rest})"
      end

      # Dotted keys config.yml may set: config-exposed entries (snake and kebab
      # leaf, yaml_aliases), the extra section keys and the map names.
      def known_config_keys
        @known_config_keys ||= ENTRIES.select(&:config_exposed?).flat_map do |entry|
          *section, leaf = entry.yaml_path
          [leaf, leaf.tr("_", "-"), *Array(entry.yaml_aliases)].map { |l| [*section, l].join(".") }
        end.to_set.merge(SECTION_EXTRA_KEYS.flat_map { |s, leaves| leaves.map { |l| "#{s}.#{l}" } })
                                .merge(FREE_FORM_MAPS).merge(MAP_ENTRY_KEYS.keys).freeze
      end

      private

      def known_sections
        @known_sections ||= known_config_keys.filter_map { |k| k.split(".").first if k.include?(".") }.to_set.freeze
      end

      # Keys replaced by another, and what the warning adds: it names the new
      # one (no alias). A key removed with nothing in its place has nil.
      PARENT_ANSWERS_HINT = "hard, standard or soft; see docs/guardrails.md"
      SYSTEM_ONE_MOVED_HINT = "it has moved: until all of host, model and timeout_ms have, nothing is judged or " \
                              "auto-allowed, and every ask goes to you; see docs/configuration.md"
      REPLACED_KEYS = {
        "guardrails.parent_approvals" => ["guardrails.parent_answers", PARENT_ANSWERS_HINT],
        "turn.parent_continue" => ["guardrails.parent_answers", PARENT_ANSWERS_HINT],
        "guardrails.system_one.host" => ["system_one.host", SYSTEM_ONE_MOVED_HINT],
        "guardrails.system_one.model" => ["system_one.model", SYSTEM_ONE_MOVED_HINT],
        "guardrails.system_one.timeout_ms" => ["system_one.timeout_ms", SYSTEM_ONE_MOVED_HINT],
        "context.peer_turns" => ["peer.turns", "a peer's messages have their own budget (docs/peers.md)"],
        "session.shared" => [nil, "chi always runs attached"]
      }.freeze

      # nil when +dotted+ is a key the file may hold.
      def key_problem(dotted)
        return nil if known_config_keys.include?(dotted)
        return "config: #{ConfigFile.removed_transport_problem("'#{dotted}'")}" if dotted == "server.transport"

        if (replaced = REPLACED_KEYS[dotted])
          return "config: unknown key '#{dotted}': removed: #{replaced.last}" unless replaced.first

          return "config: unknown key '#{dotted}': replaced by '#{replaced.first}' (#{replaced.last})"
        end

        entry = find_by_key(dotted)
        if entry
          where = entry.cli_exposed? ? "#{entry.env_key} or #{entry.cli_flag}" : entry.env_key
          return "config: '#{dotted}' can't be set in config.yml; use #{where}"
        end

        canonical = ENTRIES.select(&:config_exposed?).map(&:key) + known_sections.to_a +
                    SECTION_EXTRA_KEYS.flat_map { |s, leaves| leaves.map { |l| "#{s}.#{l}" } } + FREE_FORM_MAPS + MAP_ENTRY_KEYS.keys
        # A flat SAMAGOTCHI_* key (the env name) compares by its nested form.
        probe = dotted.start_with?("SAMAGOTCHI_") ? dotted.delete_prefix("SAMAGOTCHI_").downcase : dotted
        unknown_key_message(dotted, probe, canonical)
      end

      def map_entry_problems(map, value)
        return [] unless value.is_a?(Hash)

        allowed = MAP_ENTRY_KEYS.fetch(map)
        value.flat_map do |name, entry|
          next [] unless entry.is_a?(Hash)

          (entry.keys.map(&:to_s) - allowed).map do |k|
            next "config: #{ConfigFile.removed_transport_problem("'hosts.#{name}.transport'")}" if map == "hosts" && k == "transport"

            unknown_key_message("#{map}.#{name}.#{k}", k, allowed, prefix: "#{map}.#{name}.")
          end + (map == "hosts" ? host_model_problems(name, entry["models"]) : [])
        end
      end

      # hosts.<name>.models' entries, one level further down.
      def host_model_problems(host, models)
        return [] unless models.is_a?(Hash)

        models.flat_map do |id, model|
          next [] unless model.is_a?(Hash)

          prefix = "hosts.#{host}.models.#{id}."
          (model.keys.map(&:to_s) - HOST_MODEL_KEYS).map do |k|
            unknown_key_message("#{prefix}#{k}", k, HOST_MODEL_KEYS, prefix: prefix)
          end + price_key_problems("#{prefix}price.", model["price"])
        end
      end

      # A price key's old name: the warning suggests the new one.
      RENAMED_PRICE_KEYS = { "cached" => "cache_read" }.freeze

      def price_key_problems(prefix, price)
        return [] unless price.is_a?(Hash)

        (price.keys.map(&:to_s) - MODEL_PRICE_KEYS).map do |k|
          # A renamed key is compared by its new name, so that name is the hint.
          unknown_key_message("#{prefix}#{k}", RENAMED_PRICE_KEYS.fetch(k, k), MODEL_PRICE_KEYS, prefix: prefix)
        end
      end

      # "config: unknown key 'x'", with a "did you mean" naming the candidates
      # within edit distance 2 of +probe+ (closest first) and the ones that
      # share its last segment, at most three.
      def unknown_key_message(key, probe, candidates, prefix: "")
        candidates = candidates.uniq
        near = near_names(probe, candidates)
        close = (near + candidates.select { |c| c.split(".").last == probe.split(".").last }).uniq.first(3)
        hint = close.empty? ? "" : " (did you mean #{close.map { |c| "'#{prefix}#{c}'" }.join(" or ")}?)"
        "config: unknown key '#{key}'#{hint}"
      end

      def levenshtein(a, b)
        prev = (0..b.size).to_a
        a.each_char.with_index(1) do |ca, i|
          cur = [i]
          b.each_char.with_index(1) do |cb, j|
            cur << [prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (ca == cb ? 0 : 1)].min
          end
          prev = cur
        end
        prev.last
      end
    end
  end

  # Global config-file access: the single YAML reader (cached per
  # path+mtime+size), plus the map-shaped helpers the registry excludes
  # (hosts, model_aliases) and the recap section resolution. All of it
  # shares Config's precedence (CLI > ENV > file > default) for scalars.
  module ConfigFile
    CONFIG_DIR = "samagotchi"
    CONFIG_FILE = "config.yml"
    MODEL_ALIASES_KEY = "model_aliases"
    MODELS_KEY = "models"

    module_function

    # What reading a file gave: +key+ its [mtime, size] (nil: read it again
    # next time), +data+ what #read_yaml answers, +problem+ why it gives no
    # settings of its own (Config::FileProblem, nil when nothing is wrong),
    # +last_good+ the last mapping that parsed.
    FileRead = Data.define(:key, :data, :problem, :last_good)
    NO_FILE = FileRead.new(key: nil, data: nil, problem: nil, last_good: nil)
    private_constant :FileRead, :NO_FILE

    # How long the first read waits before it tries a broken file again: it
    # may be a save in progress.
    FIRST_READ_WAIT = 0.1

    # Single YAML reader for the global config file. Memoised per
    # (path, mtime, size) so repeated Config.get / map-helper calls within a
    # process parse the file at most once per on-disk change. Returns the
    # parsed Hash, nil for a missing or an empty file. While the file doesn't
    # parse, isn't a mapping or can't be read (#problem says so) it is the
    # last Hash that did parse, nil when this process never read one.
    def read_yaml(env: ENV, path: global_path(env: env))
      path && file_read(path).data
    end

    # Why the file gives no settings now; nil while it parses, is empty or
    # isn't there.
    # @return [Config::FileProblem, nil]
    def problem(env: ENV, path: global_path(env: env))
      path && file_read(path).problem
    end

    # "<path> doesn't parse near line 3 (…), so none of its settings are
    # loaded. Fix it in an editor" (or: only its last good ones are used):
    # why something set in the file is missing (the caller says what to do
    # then), nil while nothing is wrong with it.
    def broken_line(env: ENV, path: global_path(env: env))
      problem = problem(env: env, path: path) or return
      effect = problem.kept ? "only its last good settings are used" : "none of its settings are loaded"
      "#{Paths.tilde(path)} #{problem.text}, so #{effect}. Fix it in an editor"
    end

    def file_read(path)
      cache = @yaml_cache ||= {}
      hit = cache[path]
      key = file_key(path)
      unless key
        # The last good settings outlive a gap in an editor's save.
        hit&.last_good ? cache[path] = NO_FILE.with(last_good: hit.last_good) : cache.delete(path)
        Config::RestartWatch.notify(path, nil, nil)
        return NO_FILE
      end
      return hit if hit && hit.key == key

      # One assignment, so another thread never sees half of it.
      read = parse_file(path, key, hit&.last_good)
      if read.problem && hit.nil?
        sleep(FIRST_READ_WAIT)
        read = parse_file(path, key, nil) if (key = file_key(path))
      end
      cache[path] = read
      if read.problem
        Config::RestartWatch.unreadable(path, read.key, read.problem.detail)
      else
        Config::RestartWatch.notify(path, key, read.data)
      end
      read
    end
    private_class_method :file_read

    # @return [Array, nil] [mtime, size], nil when there is no such file
    def file_key(path)
      stat = File.stat(path)
      [stat.mtime.to_r, stat.size] if stat.file?
    rescue SystemCallError
      nil
    end
    private_class_method :file_key

    def parse_file(path, key, last_good)
      data = YAML.safe_load_file(path, permitted_classes: [], aliases: false)
      return FileRead.new(key: key, data: data, problem: nil, last_good: data || last_good) if data.nil? || data.is_a?(Hash)

      broken_read(Config::FileProblem::NOT_A_MAPPING, key, last_good)
    rescue SystemCallError => e
      # Its mode can change, or a file handle come free, with the same key.
      broken_read(Config::FileProblem.of(e, source: nil), key, last_good).with(key: nil)
    rescue StandardError => e
      broken_read(Config::FileProblem.of(e, source: -> { File.read(path, encoding: "BOM|UTF-8") }), key, last_good)
    end
    private_class_method :parse_file

    def broken_read(problem, key, last_good)
      FileRead.new(key: key, data: last_good, problem: problem.with(version: key, kept: !last_good.nil?), last_good: last_good)
    end
    private_class_method :broken_read

    # Calls +on_change+ with one line ("server.port changed — applies after a
    # worker restart") when config.yml changes a setting this process only
    # reads at its start (Config::RestartWatch). Checked when the file is
    # read again (#read_yaml), once per key per new value: none at start,
    # none for a value back at its start value, none while the file doesn't
    # parse (that warns once).
    # @param process [Symbol] :worker or :web
    # @return [Proc] unsubscribes
    def watch_restart_settings!(process:, env: ENV, &)
      path = global_path(env: env)
      data = read_yaml(env: env, path: path)
      Config::RestartWatch.watch(process: process, path: path, data: data, file_key: file_key(path), &)
    end

    # Print +message+ to stderr unless this process already did. The config
    # is read again for every HostRegistry, worker env and model lookup, so a
    # warning about the file would otherwise repeat several times per run.
    def warn_once(message)
      @warn_once_mutex ||= Mutex.new
      first = @warn_once_mutex.synchronize { (@warned ||= Set.new).add?(message) }
      Samagotchi::Log.warn(:config, "config_warning", echo: message) if first
    end

    # A `vision:` setting (hosts entry or models: entry): true, false, or nil
    # when unset. Anything else warns once and counts as unset.
    def vision_flag(value, where) = bool_flag(value, where, "vision")

    # A `window_tokens:` setting (hosts entry or models: entry): a positive
    # integer, nil when unset; anything else warns once and counts as unset.
    def window_tokens(value, where)
      return nil if value.nil?

      tokens = Integer(value.to_s.strip, exception: false)
      return tokens if tokens&.positive?

      warn_once "Warning: #{where}: window_tokens must be a positive number of tokens; ignored"
      nil
    end

    # A true/false setting +key+ of a map entry, nil when unset; anything
    # else warns once and counts as unset.
    def bool_flag(value, where, key)
      return nil if value.nil?
      return value if [true, false].include?(value)

      text = value.to_s.strip.downcase
      return true if text == "true"
      return false if text == "false"

      warn_once "Warning: #{where}: #{key} must be true or false; ignored"
      nil
    end

    # Request keys chi sets itself; a `sampling:` map can't override them.
    # (Length caps would need their own semantics.) `id_slot` too: pinning
    # every request to one llama.cpp slot makes a request after an idle
    # gap skip the server's prompt cache (measured: 0.5 s → 12 s).
    SAMPLING_RESERVED_KEYS = %w[model messages prompt stream stream_options tools tool_choice stop n_predict
                                max_tokens n parallel_tool_calls response_format cache_prompt id_slot].freeze

    # A `sampling:` setting (hosts entry or models: entry): request parameters
    # passed through to the provider as written (keys symbolized, nested maps
    # too, so e.g. chat_template_kwargs works). A null value means "don't
    # send it" (a null temperature also keeps the empty-answer retry from
    # setting one). Not a map: warns once, nil. Reserved keys warn once and
    # are dropped. nil when nothing is left.
    def sampling_map(value, where)
      return nil if value.nil?

      unless value.is_a?(Hash)
        warn_once "Warning: #{where}: sampling must be a map of request parameters; ignored"
        return nil
      end

      result = value.each_with_object({}) do |(raw_key, raw_value), acc|
        key = raw_key.to_s.strip
        next if key.empty?

        if SAMPLING_RESERVED_KEYS.include?(key)
          warn_once "Warning: #{where}: sampling.#{key} is set by chi; ignored"
          next
        end
        acc[key.to_sym] = deep_symbolize(raw_value)
      end
      result.empty? ? nil : result.freeze
    end

    def deep_symbolize(value)
      case value
      when Hash then value.to_h { |k, v| [k.to_s.to_sym, deep_symbolize(v)] }.freeze
      when Array then value.map { |v| deep_symbolize(v) }.freeze
      else value
      end
    end

    # Forget the warnings already printed (specs).
    def reset_warnings!
      @warned = nil
    end

    # Invalidate the parsed-YAML cache (called after writers modify the file);
    # the last good settings are forgotten too.
    def clear_yaml_cache!(path = nil)
      cache = @yaml_cache
      return if cache.nil?

      if path
        cache.delete(path)
      else
        cache.clear
      end
    end

    # Check config.yml once at start (warnings for keys the code doesn't
    # read, and for SAMAGOTCHI_SERVER_TRANSPORT) and clear the CLI settings. Nothing is copied into ENV: every
    # Config.get reads the file again when it changed, so a long-lived
    # process (chi web) and the workers it spawns see edits, and a file
    # value reports origin :file. Returns true if the file existed.
    def load!(env: ENV, path: global_path(env: env))
      existed = File.file?(path)
      raw = read_yaml(env: env, path: path) || {}
      check_removed_apis!(raw, env: env)
      unless env[REMOVED_TRANSPORT_ENV].to_s.strip.empty?
        Log.warn(:config, "config_key", echo: "Warning: #{removed_transport_problem(REMOVED_TRANSPORT_ENV)}")
      end
      if existed
        Samagotchi::Config.validate_yaml_sections(raw).each { |w| Log.warn(:config, "config_key", echo: "Warning: #{w}") }
      end
      Samagotchi::Config.reload!(cli_overrides: {})
      existed
    end

    # Raises RemovedApi for the first api/transport in +data+ (config.yml)
    # or the environment that names a removed one: config.yml's
    # hosts.<name>.api, and the removed transport keys (server.transport,
    # hosts.<name>.transport, SAMAGOTCHI_SERVER_TRANSPORT), which with
    # another value only warn (#removed_transport_problem). Run once at
    # start (#load!); a hosts entry read later says the same through
    # HostConfig.parse and is left out.
    def check_removed_apis!(data, env: ENV)
      env_value = env[REMOVED_TRANSPORT_ENV]
      raise RemovedApi.new(REMOVED_TRANSPORT_ENV, env_value.to_s.strip) if removed_api?(env_value)

      server = data["server"] if data.is_a?(Hash)
      value = server["transport"] if server.is_a?(Hash)
      raise RemovedApi.new("config.yml server.transport", value) if removed_api?(value)

      hosts = data[HOSTS_KEY] if data.is_a?(Hash)
      return unless hosts.is_a?(Hash)

      hosts.each do |name, cfg|
        next unless cfg.is_a?(Hash)

        %w[api transport].each do |key|
          value = cfg[key]
          raise RemovedApi.new("config.yml hosts.#{name}.#{key}", value) if removed_api?(value)
        end
      end
    end

    # Whether +value+ (as written) names a removed api/transport.
    def removed_api?(value)
      REMOVED_APIS.include?(value.to_s.strip.downcase)
    end

    def config_dir(env: ENV)
      File.join(Paths.config_home(env: env), CONFIG_DIR)
    end

    def global_path(env: ENV)
      File.join(config_dir(env: env), CONFIG_FILE)
    end

    # A key chi no longer reads, set to anything but a removed api (that is
    # a RemovedApi): config.yml server.transport, a hosts entry's
    # transport: or the environment variable. llama.cpp is the one
    # raw-prompt transport, so the key changes nothing: a warning, the
    # config still loads. +where+ names it as the reader shows it.
    def removed_transport_problem(where)
      "#{where} was removed: llama.cpp is chi's only raw-prompt transport " \
        "(a hosts entry without api: is api: llama_cpp); remove it"
    end

    REMOVED_TRANSPORT_ENV = "SAMAGOTCHI_SERVER_TRANSPORT"
    HOSTS_KEY = "hosts"
    # api/transport values chi no longer has: its own mlx_lm.server and
    # oMLX transports, gone for their OpenAI chat endpoint (api: openai).
    REMOVED_APIS = %w[mlx omlx].freeze

    # A config naming a removed api/transport (REMOVED_APIS). The message
    # is the one line the user sees: where, the value, what to write.
    class RemovedApi < StandardError
      # @param where [String] e.g. "config.yml hosts.mac.api"
      # @param value [String] the removed value as written
      def initialize(where, value)
        super("#{where}: #{value} was removed; for mlx_lm.server or oMLX use url: http://HOST:PORT/v1, api: openai in a hosts: entry")
      end
    end
    # How chi talks to a host: llama_cpp (the raw-prompt loop over
    # llama.cpp's own API, also what a hosts entry without api: talks), or a
    # chat api the chat loop talks (LLM::Adapters): openai (Chat Completions
    # against <host>/v1) or anthropic (Messages).
    VALID_APIS_FOR_CONFIG = %w[llama_cpp openai anthropic].freeze
    HOST_NAME_RE = /\A[a-z0-9][a-z0-9._-]*\z/i
    ENV_NAME_RE = /\A[A-Za-z_][A-Za-z0-9_]*\z/

    # Resolve the `recap:` section through the Config registry so scalar
    # recap settings share the single precedence path (CLI > ENV > file >
    # default). Returns false when explicitly disabled (file `recap: false`
    # or `recap: {enabled: false}` / SAMAGOTCHI_RECAP_ENABLED=false), nil when
    # nothing recap-related is configured, otherwise a Hash of the present
    # values (nil entries for absent ones).
    def recap_config(env: ENV, path: global_path(env: env))
      data = read_yaml(env: env, path: path) || {}
      section = data["recap"]
      return false if section == false

      opts = { file_data: data, env: env, cli_overrides: Samagotchi::Config.cli_overrides }
      return false if Samagotchi::Config.resolve("recap.enabled", **opts) == false

      base_url = nonempty_str(Samagotchi::Config.resolve("recap.base_url", **opts))
      host_ref = nonempty_str(Samagotchi::Config.resolve("recap.host_ref", **opts))
      model = nonempty_str(Samagotchi::Config.resolve("recap.model", **opts))
      return nil if base_url.nil? && host_ref.nil? && model.nil?

      {
        host_ref: host_ref,
        base_url: base_url,
        model: model,
        inactivity: Samagotchi::Config.resolve("recap.inactivity", **opts),
        timeout: Samagotchi::Config.resolve("recap.timeout", **opts),
        min_user_turns: Samagotchi::Config.resolve("recap.min_user_turns", **opts),
        sentences: Samagotchi::Config.resolve("recap.sentences", **opts)
      }
    end

    # Resolve the `memories:` section: the baseline list of memory entries
    # preloaded into the system prompt. Same shape as CLI `--memory` values:
    # bare names or `scope/name` refs. Accepts a YAML list of strings or a
    # single comma-separated string (commas inside list items are split too).
    # Returns [] when the section is absent, false, or malformed.
    def preloaded_memories(env: ENV, path: global_path(env: env))
      data = read_yaml(env: env, path: path)
      raw = data["memories"] if data.is_a?(Hash)
      return [] if raw.nil? || raw == false

      items = raw.is_a?(Array) ? raw : [raw]
      items.flat_map { |v| v.to_s.split(",") }.map(&:strip).reject(&:empty?)
    rescue StandardError # degrade-ok: Config↔Log: Log resolves its file and level through Config
      []
    end

    # Resolve the `append_system_prompt:` list: files whose text goes into
    # the system prompt after AGENTS.md (SystemPrompt). A YAML list of
    # strings or a single string; ~ is expanded, a relative entry is kept as
    # written (resolved against the cwd the prompt is built in). [] when
    # the key is absent or malformed.
    # @return [Array<String>]
    def appended_prompt_files(env: ENV, path: global_path(env: env))
      data = read_yaml(env: env, path: path)
      raw = data["append_system_prompt"] if data.is_a?(Hash)
      items = case raw
              when Array then raw
              when String then [raw]
              else []
              end
      items.select { |v| v.is_a?(String) }.map(&:strip).reject(&:empty?).filter_map { |v| expand_appended_entry(v) }
    rescue StandardError # degrade-ok: Config↔Log: Log resolves its file and level through Config
      []
    end

    # An append_system_prompt: entry with ~ expanded; nil (skipped, logged)
    # for a ~user that doesn't exist, so the other entries still load.
    def expand_appended_entry(entry)
      entry.start_with?("~") ? File.expand_path(entry) : entry
    rescue ArgumentError => e
      Samagotchi::Log.warn(:config, "appended_prompt_file_skipped", entry: entry, error: e.message) if defined?(Samagotchi::Log)
      nil
    end

    # Parse a model string that may be qualified as "host_alias:model"
    # Returns [host_alias_or_nil, bare_model] (ModelRef.split)
    def parse_host_qualified_model(raw, hosts: nil)
      ModelRef.split(raw, hosts: hosts)
    end

    # Hosted providers' names, which no local model family uses: as a
    # prefix they always mean a host ("openai:gpt-4o"). "mistral" and
    # "deepseek" are left out: Ollama has mistral:7b and deepseek-* tags.
    PROVIDER_HOST_NAMES = %w[openrouter openai anthropic google gemini groq xai together fireworks].freeze

    # The host a model ref names when that host isn't configured, or nil.
    # A ':' in a model id is often a tag (qwen3:8b, org/model:Q4_K_M), so
    # the prefix counts as a host only when it could be a host name and
    # either the rest looks like a hosted provider's org/model id
    # ("nosuch:anthropic/claude-sonnet-4"; Ollama-style tags never hold a
    # '/') or the prefix is a provider's name (PROVIDER_HOST_NAMES).
    def unknown_host_prefix(raw, hosts:)
      prefix, rest = raw.to_s.strip.split(":", 2)
      return nil if rest.to_s.strip.empty? || !prefix.match?(HOST_NAME_RE)
      return nil unless rest.include?("/") || PROVIDER_HOST_NAMES.include?(prefix.downcase)

      prefix = prefix.downcase
      hosts.keys.map { |k| k.to_s.downcase }.include?(prefix) ? nil : prefix
    end

    # A top-level section of config.yml as written (nil when absent; of the
    # last good file while it doesn't parse); a reader checks its shape.
    def section(name, env: ENV, path: global_path(env: env))
      data = read_yaml(path: path)
      data.is_a?(Hash) ? data[name] : nil
    end

    # config.yml `bundles:`: each bundle's settings by name, for its hooks.
    # @return [Hash{String => Hash}] {} when absent; a section that isn't a
    #   mapping warns and counts as absent
    def bundle_settings(env: ENV, path: global_path(env: env))
      raw = section("bundles", env: env, path: path)
      return {} if raw.nil?

      unless raw.is_a?(Hash)
        Log.warn(:hooks, "bundles_section_invalid", echo: "[samagotchi:hooks] config.yml bundles: must be a mapping of bundle name to settings; ignored")
        return {}
      end

      raw.each_with_object({}) { |(name, value), acc| acc[name.to_s] = value.is_a?(Hash) ? value : {} }
    rescue StandardError # degrade-ok: Config↔Log: Log resolves its file and level through Config
      {}
    end

    # @return [Array<String>] Config::OnDemand.names
    def bundles_on_demand(env: ENV, path: global_path(env: env)) = Config::OnDemand.names(section("bundle", env: env, path: path))

    def model_aliases(env: ENV, path: global_path(env: env))
      aliases_in(read_yaml(env: env, path: path))
    rescue StandardError # degrade-ok: Config↔Log: Log resolves its file and level through Config
      {}
    end

    def aliases_in(data)
      raw = data[MODEL_ALIASES_KEY] if data.is_a?(Hash)
      return {} unless raw.is_a?(Hash)

      raw.each_with_object({}) do |(k, v), result|
        key = k.to_s.strip
        # `served` is reserved (ServedRef): main:served never goes through an alias.
        next if key.empty? || key.casecmp?(SERVED_WORD)

        val = v.to_s.strip
        next if val.empty?

        result[key.downcase] = val
      end
    end
    private_class_method :aliases_in

    # Words /model takes as arguments (clear/default/none/off reset the
    # runtime model), so no alias may be named after one.
    RESERVED_MODEL_ALIASES = %w[clear default none off].freeze
    # The model value "whatever the host serves now" (ServedRef::WORD, kept
    # equal by its spec; not required here, the config loads light): never
    # an alias name.
    SERVED_WORD = "served"

    # What is wrong with +alias_name+ as an alias for +target+, or nil.
    def model_alias_error(alias_name, target)
      alias_key = alias_name.to_s.strip
      return "alias name is required" if alias_key.empty?

      lowered_key = alias_key.downcase
      return "alias name '#{alias_key}' is reserved" if RESERVED_MODEL_ALIASES.include?(lowered_key) || lowered_key == SERVED_WORD
      return "alias name must not contain whitespace" if alias_key.match?(/\s/)
      return "alias name must not start with '-'" if alias_key.start_with?("-")
      return "alias name must not contain '/'" if alias_key.include?("/")
      return "alias name must match /[a-z0-9][a-z0-9._-]*/i (got '#{alias_key}')" unless alias_key.match?(/\A[a-z0-9][a-z0-9._-]*\z/i)
      return "alias must not point to itself" if lowered_key == target.to_s.strip.downcase

      nil
    end

    def nonempty_str(value)
      str = value.to_s.strip
      str.empty? ? nil : str
    end
    private_class_method :nonempty_str
  end
end

require_relative "config/file_writing"
