# frozen_string_literal: true

require_relative "registry"
require_relative "../tool_declarations"
require_relative "../paths"
require_relative "../project_env"
require_relative "execute"
require_relative "read"
require_relative "write"
require_relative "memory"
require_relative "edit"
require_relative "task_create"
require_relative "task_get"
require_relative "task_list"
require_relative "task_stop"
require_relative "task_wait"
require_relative "web_fetch"
require_relative "register_reminder"
require_relative "cancel_reminder"
require_relative "list_reminders"
require_relative "schedule_task"
require_relative "list_schedules"
require_relative "cancel_schedule"
require_relative "list_sessions"
require_relative "list_projects"
require_relative "project_memory"
require_relative "send_note"
require_relative "ask_session"
require_relative "forward"
require_relative "context_read"
require_relative "delegate"
require_relative "delegate_result"
require_relative "ask_user_question"
require_relative "forget_outputs"
require_relative "objectives_tool"
require_relative "plugin_reload"
require_relative "../guardrails/parent_approvals"
require_relative "../guardrails/pair_boundary"
require_relative "../model_profile"

module Samagotchi
  module Tools
    # chi's own tools as Registry entries: each schema from
    # ToolDeclarations::TOOL_SCHEMAS, with a handler (call, kctx) that runs
    # its class. kctx (ToolHost::ToolContext) gives what some need from the
    # tool host: the reminder store, the peers, the model key, the muted memory
    # read and the ask-user flow.
    module Builtins
      CLASSES = [
        Execute,
        Read,
        Write,
        MemoryRead,
        MemoryWrite,
        Edit,
        TaskCreate,
        TaskGet,
        TaskList,
        TaskStop,
        TaskWait,
        WebFetch,
        RegisterReminder,
        CancelReminder,
        ListReminders,
        ScheduleTask,
        ListSchedules,
        CancelSchedule,
        ListSessions,
        ListProjects,
        ProjectMemory,
        SendNote,
        AskSession,
        Forward,
        ContextRead,
        Delegate,
        DelegateResult,
        AskUserQuestion,
        ObjectivesTool,
        PluginReload
      ].freeze
      # The built-ins an LLM context layer adds (offered only under it).
      LAYER_CLASSES = [ForgetOutputs].freeze

      # The handlers that pass more than the call's content.
      HANDLERS = {
        MemoryRead::NAME => ->(call, kctx) { kctx.muted_memory_read(call) },
        MemoryWrite::NAME => lambda do |call, kctx|
          MemoryWrite.call(call[:content], path: call[:path], scope: call[:scope], description: call[:description],
                                           current_model_only: truthy?(call[:current_model_only]),
                                           model_key: kctx.model_key, remove: truthy?(call[:remove]))
        end,
        Write::NAME => ->(call, _kctx) { Write.call(call[:content], path: call[:path]) },
        Read::NAME => lambda do |call, _kctx|
          Read.call(call[:content], start_line: call[:start_line], end_line: call[:end_line])
        end,
        Edit::NAME => lambda do |call, _kctx|
          Edit.call(path: call[:path], old_text: call[:old_text], new_text: call[:new_text],
                    start_line: call[:start_line], end_line: call[:end_line])
        end,
        TaskCreate::NAME => lambda do |call, kctx|
          next Execute.not_run(stop_reason_proc(kctx)) if cancelled_proc(kctx).call

          TaskCreate.call(call[:content], cwd: call[:cwd], env: call[:env],
                          marker_env: task_marker_env(kctx, call[:env]))
        end,
        TaskWait::NAME => lambda do |call, kctx|
          TaskWait.call(call[:content], timeout: call[:timeout], tail_lines: call[:tail_lines],
                                        done_pattern: call[:done_pattern], cancelled: cancelled_proc(kctx),
                                        message_waiting: input_waiting_proc(kctx))
        end,
        Execute::NAME => lambda do |call, kctx|
          Execute.call(call[:content], cwd: call[:cwd], cancelled: cancelled_proc(kctx), stop_reason: stop_reason_proc(kctx),
                                       message_waiting: input_waiting_proc(kctx),
                                       declared_names: turn_declared_names(kctx),
                                       **participant_execute(kctx, project_env(kctx).merge(parent_env(kctx))))
        end,
        RegisterReminder::NAME => lambda do |call, kctx|
          RegisterReminder.call(call[:content], reminder_store: kctx.reminder_store, description: call[:description],
                                                interval_minutes: call[:interval_minutes])
        end,
        CancelReminder::NAME => ->(call, kctx) { CancelReminder.call(call[:content], reminder_store: kctx.reminder_store) },
        ListReminders::NAME => ->(call, kctx) { ListReminders.call(call[:content], reminder_store: kctx.reminder_store) },
        ScheduleTask::NAME => lambda do |call, kctx|
          ScheduleTask.call(call[:content], title: call[:title], prompt: call[:prompt], every: call[:every],
                            weekday: call[:weekday], time: call[:time], date: call[:date], mode: call[:mode],
                            keep_links: call[:keep_links], peers: kctx.peers)
        end,
        ListSchedules::NAME => lambda do |call, kctx|
          ListSchedules.call(call[:content], include_disabled: call[:include_disabled], all: call[:all], peers: kctx.peers)
        end,
        CancelSchedule::NAME => lambda do |call, kctx|
          CancelSchedule.call(call[:content], all: call[:all], peers: kctx.peers)
        end,
        ListSessions::NAME => ->(call, kctx) { ListSessions.call(call[:content], peers: kctx.peers, cwd: call[:cwd]) },
        ListProjects::NAME => ->(call, kctx) { ListProjects.call(call[:content], peers: kctx.peers, muted: kctx.muted_memory_names) },
        ProjectMemory::NAME => lambda do |call, kctx|
          ProjectMemory.call(call[:content], project: call[:project], peers: kctx.peers,
                             model_key: kctx.model_key, fallback_model_key: kctx.fallback_model_key,
                             muted: kctx.muted_memory_names)
        end,
        SendNote::NAME => ->(call, kctx) { SendNote.call(call[:content], session: call[:session], peers: kctx.peers) },
        AskSession::NAME => lambda do |call, kctx|
          AskSession.call(call[:content], session: call[:session], token: call[:token], peers: kctx.peers)
        end,
        Forward::NAME => lambda do |call, kctx|
          Forward.call(session: call[:session], project: call[:project], note: call[:note], message: call[:message],
                       start: truthy?(call[:start]), peers: kctx.peers, turn: kctx.turn)
        end,
        ContextRead::NAME => lambda do |call, kctx|
          ContextRead.call(call[:content], offset: call[:offset], limit: call[:limit], peers: kctx.peers)
        end,
        Delegate::NAME => lambda do |call, kctx|
          Delegate.call(call[:content], model: call[:model], session: call[:session], cwd: call[:cwd],
                                        toolkit: call[:toolkit], bundles: call[:bundles], wait: call[:wait],
                                        timeout: call[:timeout], peers: kctx.peers)
        end,
        DelegateResult::NAME => lambda do |call, kctx|
          DelegateResult.call(call[:content], session: call[:session], timeout: call[:timeout], peers: kctx.peers)
        end,
        AskUserQuestion::NAME => ->(call, kctx) { kctx.ask_user_question(call) },
        ObjectivesTool::NAME => ->(call, kctx) { ObjectivesTool.call(call, peers: kctx.peers) },
        PluginReload::NAME => ->(call, kctx) { PluginReload.call(call, switch: kctx.plugin_switch, turn: kctx.turn) },
        ForgetOutputs::NAME => ->(call, kctx) { kctx.forget_outputs(call) }
      }.freeze

      module_function

      # What execute and task_create export into the commands they run: a
      # chi started there answers as a parent agent
      # (Guardrails::ParentApprovals.parent_process?, held to
      # Guardrails::ParentPolicy), even under a PTY
      # wrapper. The session's id, "chi" without one. And the model the
      # session runs on (SAMAGOTCHI_SESSION_MODEL, read live, so right after
      # /model), which chi self reports; unset when unknown, so a value
      # inherited from an outer session never passes for this one. So too
      # the session's own thinking level (SAMAGOTCHI_SESSION_THINKING, unset
      # without one), which chi self puts first, and its own reasoning_history
      # level (SAMAGOTCHI_SESSION_REASONING_HISTORY, the same way). A
      # worker's `chi --model X` default (ModelProfile::MODEL_FROM_CLI_ENV)
      # is unset: it was that run's, not the default of a chi run here.
      # A set XDG_STATE_HOME / XDG_CONFIG_HOME goes in absolute (Paths), so
      # a chi run in another cwd (chi send) reads this chi's dirs.
      def parent_env(kctx, env: ENV)
        peers = kctx.peers
        id = peers&.session_id
        model = peers&.model_ref
        { Guardrails::ParentApprovals::PARENT_SESSION_ENV => id.to_s.empty? ? "chi" : id.to_s,
          SESSION_MODEL_ENV => model.to_s.empty? ? nil : model.to_s,
          SESSION_THINKING_ENV => peers&.thinking&.to_s,
          SESSION_REASONING_HISTORY_ENV => peers&.reasoning_history&.to_s }.merge(cli_model_unset(env)).merge(xdg_absolute(env))
      end

      # The session's project env (ProjectEnv.current: the worker's mise env,
      # the chi shim first on PATH) for the commands the owner's turns run;
      # less what every tool runs without (SpawnEnv::SANITIZED_ENV_KEYS).
      # A participant's turn gets none of it: a project's [env] may load its
      # .env files.
      def project_env(kctx)
        kctx.participant_mode ? {} : ProjectEnv.tools_env
      end

      # execute's env: and on_timeout: for the running turn. A participant's
      # turn runs without the variables whose names hold a secret
      # (Guardrails::PairBoundary.scrubbed_env), and a command still running
      # at the limit is killed, never handed over as a background task that
      # would outlive their turn; the owner's turns as configured.
      def participant_execute(kctx, env)
        return { env: env } unless kctx.participant_mode

        { env: env.merge(Guardrails::PairBoundary.scrubbed_env), on_timeout: :kill }
      end

      # The XDG dirs set in +env+, made absolute (nothing for an unset one).
      def xdg_absolute(env = ENV)
        Paths.absolute_xdg(env: env)
      end

      # The unsets that keep a `chi --model X` worker's default from passing
      # for the default of a chi run here (nothing when it wasn't the CLI's).
      def cli_model_unset(env = ENV)
        ModelProfile.cli_model_unset(env)
      end

      SESSION_MODEL_ENV = "SAMAGOTCHI_SESSION_MODEL"
      SESSION_THINKING_ENV = "SAMAGOTCHI_SESSION_THINKING"
      SESSION_REASONING_HISTORY_ENV = "SAMAGOTCHI_SESSION_REASONING_HISTORY"

      # task_create's parent_env, less what the model set in its env (a
      # SAMAGOTCHI_DEFAULT_MODEL or an XDG dir it asked for stays; chi's own
      # markers are reserved, the model's env can't set them).
      def task_marker_env(kctx, env)
        given = env.is_a?(Hash) ? env.keys.map(&:to_s) : []
        project_env(kctx).merge(parent_env(kctx)).reject { |key, _| given.include?(key) }
      end

      # Stop flips the turn's controller, seen through the Engine's PeerView
      # (as DelegateWait does); a bare host has no peers: never cancelled.
      def cancelled_proc(kctx)
        peers = kctx.peers
        -> { !!peers&.cancelled? }
      end

      # The turn's declared tool names (kctx.turn.surface.declared_names),
      # nil for a context without a surface: the hand-over
      # and the kill-mode hint then name every task tool, as today.
      def turn_declared_names(kctx)
        kctx.turn.surface&.declared_names
      end

      # A person's message waits for the turn's next boundary
      # (Engine#input_waiting?, through its PeerView): a task_wait returns on
      # it, an execute hands its command over early. A bare host has no peers: never.
      def input_waiting_proc(kctx)
        peers = kctx.peers
        -> { !!peers&.input_waiting? }
      end

      # The running turn's stop reason (:signal, :manual, …), nil without one.
      def stop_reason_proc(kctx)
        peers = kctx.peers
        -> { peers&.cancel_reason }
      end

      # @param command_description [Boolean] false: execute declares no
      #   description parameter (execute.description off)
      # @param policy [String, nil] llm_context.policy, the sentence
      #   forget_outputs' description carries
      # @param task_finish_notes [Boolean] a worker's session whose finish
      #   wake reports a task left running (session.task_wakes not off):
      #   execute and task_create say so (ToolDeclarations::TASK_FINISH_LINE)
      # @return [Registry] a new registry with the built-ins, in
      #   TOOL_SCHEMAS order (an Engine's own, which bundles add to), then
      #   forget_outputs, offered only under the forget layer
      def registry(command_description: true, policy: ToolDeclarations::FORGET_OUTPUTS_POLICY, task_finish_notes: false)
        by_name = CLASSES.to_h { |klass| [klass::NAME, klass] }
        registry = ToolDeclarations::TOOL_SCHEMAS.each_with_object(Registry.new) do |schema, built|
          schema = ToolDeclarations.without_command_description(schema) unless command_description
          schema = ToolDeclarations.with_task_finish_line(schema) if task_finish_notes
          klass = by_name.fetch(schema[:name])
          handler = HANDLERS.fetch(klass::NAME) { ->(call, _kctx) { klass.call(call[:content]) } }
          built.register(klass::NAME, schema: schema, handler: handler)
        end
        registry.register(ForgetOutputs::NAME, schema: ToolDeclarations.forget_outputs_schema(policy: policy),
                                               handler: HANDLERS.fetch(ForgetOutputs::NAME), layer: :forget)
        registry
      end

      # @return [Registry] the built-ins alone, frozen: a ToolHost or a
      #   ChatLoop without an Engine's registry uses it
      def default
        @default ||= registry.freeze
      end

      def truthy?(val)
        return true if val == true
        return false if val == false || val.nil?

        val.to_s.strip.downcase == "true"
      end
    end
  end
end
