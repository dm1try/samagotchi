# frozen_string_literal: true

require_relative "client"
require_relative "context_window"
require_relative "degrade"
require_relative "llm/turn_settings"
require_relative "llm_context_apply"
require_relative "llm_context_cut"
require_relative "llm_context_forget"
require_relative "llm_context_overflow"
require_relative "log"
require_relative "model_profile"
require_relative "tool_activity"
require_relative "tool_host/tool_context"
require_relative "tools/builtin_calls"
require_relative "tools/builtins"
require_relative "tools/task_runtime"
require_relative "tools/tool_surface"
require_relative "turn_context"
require_relative "working_set"

module Samagotchi
  # What runs a session's tools, for both loops (KernelLoop, LLM::ChatLoop):
  # the Engine's services a call needs (Services), the one dispatch every
  # call goes through (ToolRunner asks #dispatch_tool_call), the running
  # turn's conversation a forget_outputs call edits, and the pending
  # overflow flag. One per Engine (Engine#wire_kernel); it asks no model.
  class ToolHost
    # What the host holds of its Engine for the Engine's life, one value
    # (Engine#wire_kernel builds it; a spec's host takes one through
    # #attach): nothing per turn (a turn's TurnContext goes down the tool path).
    #
    # - hooks: the Hooks::Registry the loops fire (nil: none); the Engine's
    # - tools: the Tools::Registry #dispatch runs (the built-ins by default)
    # - reminder_store: the ReminderStore the reminder tools write (nil: none)
    # - muted_memory_names: what the session doesn't see (normalized names
    #   or a MutedMemories::Hidden, the out bundles' too), refused by
    #   memory_read; nil: none
    # - question_handler: answers ask_user_question (payload → answer
    #   string; the Engine's blocking request_question); nil: headless
    # - peers: Tools::Peers (or the Engine's PeerView): the session
    #   list_sessions and send_note speak for; nil outside a session
    # - gate: the Guardrails::Gate ToolRunner asks before each call; nil:
    #   ToolRunner's own, hooks only
    # - warmup: the Engine's PromptWarmup, asked for a slot pin per request
    #   (#take_pin) while the turn-end warm-up runs; nil: never pinned
    # - generation_guard: called before each generation with the turn's
    #   TurnContext, before the before_generation hook; the Engine's check
    #   that may stop the turn (a pair turn past its participant's cap,
    #   Engine#guard_participant_spend); nil: none
    # - plugin_switch: the agent's plugin_reload seat (Plugin::AgentSwitch:
    #   asks the user, parks the switch for the turn's end); nil without
    #   plugins
    #
    # The client is not one of them: a model switch swaps it
    # (#client=, Engine#sync_kernel_client!).
    Services = Data.define(:hooks, :tools, :reminder_store, :muted_memory_names, :question_handler, :peers, :gate,
                           :warmup, :generation_guard, :plugin_switch) do
      # A bare host's (specs, one built without its Engine): the
      # built-in tools and nothing else, or the +fields+ given.
      # @return [Services]
      def self.none(**fields)
        new(hooks: nil, tools: Tools::Builtins.default, reminder_store: nil, muted_memory_names: nil,
            question_handler: nil, peers: nil, gate: nil, warmup: nil, generation_guard: nil, plugin_switch: nil).with(**fields)
      end
    end

    # @param client [Client, nil] what #tool_output_window probes; a model
    #   switch swaps it (#client=)
    # @param model_name [String, nil] the model of #context before any run
    #   (the configured default when nil)
    # @param model_key [String, nil] that context's memory overlay key
    # @param services [Services, nil] what the host holds of its Engine
    #   (Services.none by default: the built-in tools alone)
    def initialize(client: nil, model_name: nil, model_key: nil, services: nil)
      @client = client || Client.new
      @services = services || Services.none
      # The context of the run in progress, else of the last run (#context):
      # a host whose loop ran none has its own (no turn, no settings but its
      # model name, its model key).
      @context = TurnContext.none(settings: LLM::TurnSettings.none.with(model_name: ModelProfile.required_model_name(model_name)),
                                  model_key: model_key)
      @llm_context_overflow = LLMContextOverflow.new
    end

    # @return [Services] what the host holds of its Engine (#attach)
    attr_reader :services

    # Hand the host its Engine's services, all at once: the Engine does for
    # the host of a kernel it is given (specs) what .new does for its own.
    # @param services [Services]
    # @return [Services]
    def attach(services)
      @services = services
    end

    # @return [Hooks::Registry, nil] the hooks the loops fire (Services#hooks)
    def hooks = @services.hooks
    # @return [Tools::Registry] the tools #dispatch runs (Services#tools)
    def tools = @services.tools
    # @return [ReminderStore, nil] the store the reminder tools write
    #   (Services#reminder_store)
    def reminder_store = @services.reminder_store
    # @return [Guardrails::Gate, nil] the gate ToolRunner asks before each
    #   call (Services#gate)
    def guardrail_gate = @services.gate

    # @return [LLMContextOverflow] the pending overflow flag, both loops'
    attr_reader :llm_context_overflow

    # The model client; a model switch swaps it (Engine#sync_kernel_client!).
    attr_accessor :client

    # @return [String, nil] the model key the host was built with (its own
    #   #context's, for a run given none)
    def model_key = @context.model_key

    # The model's context window as the native loop knows it (ContextWindow.resolve
    # on the client and +settings+, a turn's LLM::TurnSettings): ToolRunner
    # halves it for memory_read's overflow guard. nil when it can't be read.
    # @return [ContextWindow::Resolved, nil]
    def tool_output_window(settings = turn_settings)
      Degrade.call(:model, "context_window_unresolved") do
        ContextWindow.resolve(client: @client, model: settings&.model_name, setting: settings&.window_setting)
      end
    end

    # The generation guard for +context+'s turn, if any; one that raises
    # never breaks the turn.
    def guard_generation(context = @context)
      @services.generation_guard&.call(context)
    rescue StandardError => e
      Log.warn(:turn, "generation_guard_failed", error: "#{e.class}: #{e.message}")
      nil
    end

    # @return [TurnContext] the context of the run in progress, else of the
    #   last run (the host's own before any): its turn's settings,
    #   session folders and participant mode. Read on the turn's thread
    #   only; another thread reads the Engine's (Engine#turn_context).
    #   KernelLoop#run hands its run's over; ChatLoop keeps its own
    #   (ChatLoop#turn_context).
    attr_accessor :context

    # @return [LLM::TurnSettings] the vision, sampling, thinking and model
    #   name of the run in progress, else of the last one (#context's;
    #   KernelLoop#run sets the model name); the thinking level is its own
    #   field, since the native path sends the sampling as is.
    def turn_settings = @context.settings

    # The turn a forget_outputs call works on (LLMContextForget::Turn: its
    # conversation and ContextStatus); both loops set it as a turn starts.
    attr_accessor :llm_context_turn

    # Public entry point for executing an ALREADY-NORMALIZED internal tool call
    # (the {name:, content:, path:, scope:, …} shape).
    #
    # Both loops execute their tool calls through this single path (ToolRunner),
    # so tool execution, unknown-tool handling, and activity events are
    # shared, not duplicated. Callers are responsible for normalizing the
    # provider's native call into this shape first (see
    # Samagotchi::LLM::NativeToolNormalizer); dispatch itself never parses
    # provider text. +context+: the call's turn (TurnContext: its
    # ToolSurface, the handler's ToolContext); a bare host's own
    # (#own_context) by default.
    def dispatch_tool_call(call, context = own_context)
      dispatch(call, context)
    end

    # The context a bare host (no Engine: a spec, a bench) runs in when
    # given none: #context, with a Tools::ToolSurface built now from the
    # host's tools when it has none (Tools::ToolSurface.bare). An
    # Engine's turn always hands its own down (Engine#generate's surface).
    # @return [TurnContext]
    def own_context = Tools::ToolSurface.bare(@context, tools)

    # The model's forget_outputs call (LLMContextForget) on the running
    # turn (the loop's llm_context_turn), under +context+'s strategy (the
    # call's TurnContext); the apply rule runs on the turn's conversation at
    # once, as at a request, so the result says whether the stubs go with
    # the next request or wait for the turn's end.
    # @return [String] the tool result
    def forget_outputs(call, context)
      llm_context = context.settings&.llm_context
      turn = @llm_context_turn
      unless turn && llm_context&.active_layers&.include?(:forget)
        return "Error: forget_outputs is off (the llm_context strategy has no forget layer)"
      end

      apply = lambda {
        apply_llm_context!(turn.conversation, llm_context, context: turn.context, emit: turn.emit,
                                                           model: context.settings.model_name)
      }
      LLMContextForget.call(turn, call, llm_context: llm_context, apply: apply,
                                        pinned: ->(conversation) { pinned_ids(conversation, context) })
    end

    # The strategy's edits on +conversation+ (LLMContextApply.apply!), under
    # the turn's strategy and model name by default: the native run's
    # requests and turn end, the warm-up's copy, a forget_outputs call.
    # @return [LLMContextApply::Outcome]
    def apply_llm_context!(conversation, llm_context = turn_settings&.llm_context, model: turn_settings&.model_name, **)
      LLMContextApply.apply!(conversation, llm_context, model: model, overflow: @llm_context_overflow.for_apply(**), **)
    end

    # What a run's LLMContextPass asks for chi's own cuts under +context+'s
    # strategy (none counts as the default, window); nil under off.
    # @return [LLMContextCut::Trigger, nil]
    def llm_context_cut(context = own_context)
      llm_context = context.settings&.llm_context
      cut = llm_context&.cut || LLMContextStrategy::DEFAULT_CUT
      return if cut == :off

      LLMContextCut::Trigger.new(budget: (llm_context.budget_tokens if cut == :budget)) do |conversation, **options|
        cut_llm_context!(conversation, context, **options)
      end
    end

    # chi's own cut of +conversation+ (LLMContextCut.make!, which takes the
    # rest), for +context+'s session.
    # @return [Boolean] whether something was cut
    def cut_llm_context!(conversation, context = own_context, **)
      llm_context = context.settings&.llm_context
      place = LLMContextCut::Place.new(
        session_dir: context.session_dir, cwd: context.cwd, pinned: pinned_ids(conversation, context),
        protect_steps: llm_context&.protect_steps || LLMContextStrategy::DEFAULT_PROTECT_STEPS,
        running_tasks: Tools::TaskRuntime.running_created_in(conversation).map { |task| task[:id] },
        layers: context.llm_context_layers, model: context.settings&.model_name
      )
      LLMContextCut.make!(conversation, place, **)
    end

    private

    # The call runs on the entry the turn's surface gives it
    # (Tools::ToolSurface#entry_for: a call_tool-reached one only while the
    # toolkit reaches it that way, a reachable one by its name on a host
    # that loads tools); without one it gets ToolSurface#unknown_tool_error.
    # A context without a surface raises Tools::MissingSurface.
    def dispatch(call, context)
      model = context.settings&.model_name
      surface = Tools::ToolSurface.of(context)
      entry = surface.entry_for(call)
      unless entry
        result = surface.unknown_tool_error(call[:name], via: call[:via])
        return {
          output: result,
          activity: ToolActivity.tool_activity_event(call[:name], call, result, registry: tools, surface: surface)
        }
      end

      dump_log("tool_call", call[:content], model: model, tool: call[:name], path: call[:path], scope: call[:scope])

      if call[:called_as] == Tools::BuiltinCalls::VIA
        # A call_tool of a declared tool, run as its direct call
        # (Tools::ToolIndex#unwrap): its own record, so the alias rate
        # below counts aliases only.
        Log.info(:turn, "tool_forwarded", name: call[:name], as: call[:called_as])
      elsif call[:called_as]
        # The model's spelling for a tool an alias ran (bash → execute); its
        # rate is what the alias exists for, so it goes in the log. Tag :turn
        # like the other per-call tool logs (there is no :tool tag).
        Log.info(:turn, "tool_alias", name: call[:called_as], as: call[:name])
      end

      result = entry.handler.call(call, ToolContext.new(self, context))

      dump_log("tool_result", result, model: model, tool: call[:name])
      dispatched = {
        output: "[#{call[:name]}]\n#{result}",
        activity: ToolActivity.tool_activity_event(call[:name], call, result, registry: tools, surface: surface)
      }
      # Images the tool returned (read's ImageResult, a plugin's ToolResult):
      # ToolRunner attaches them (or says why not).
      # A text that shows part of a file (Tools::RefText): the cut of a
      # long one names that file (ToolRunner).
      if result.respond_to?(:ref_path) && result.ref_path
        dispatched[:ref_path] = result.ref_path
        dispatched[:ref_stderr_path] = result.stderr_path if result.stderr_path
      end
      # For the runner's cut: a Read::TextResult's file lines, a WebFetch::CutText.
      dispatched[:file_lines] = result.lines_held if result.respond_to?(:lines_held)
      dispatched[:cut_text] = result if result.respond_to?(:whole_text)
      # The tools a find_tools hit loads (Tools::ToolIndex::FoundText),
      # saved with a chat result (ToolResponse.single).
      dispatched[:loaded] = result.loaded if result.respond_to?(:loaded) && !Array(result.loaded).empty?
      # Which files answered a memory_read (Tools::MemoryRead::Result), so the
      # run can be stamped with them (ToolRunner#memory_stamp): nothing else
      # says which scope's file, or which overlay, read each name.
      dispatched[:memory_reads] = result.reads if result.respond_to?(:reads)
      if result.respond_to?(:images) && !Array(result.images).empty?
        dispatched[:images] = Array(result.images)
        dispatched[:image_only] = true if result.respond_to?(:image_only?) && result.image_only?
      end
      dispatched
    rescue StandardError => e
      dump_log("tool_error", e.message, model: context.settings&.model_name, tool: call[:name], error: e.class.name)
      result = "Error: #{e.message}"
      # No surface (Tools::MissingSurface from ToolSurface.of): no row either,
      # it would read the surface again.
      activity = surface && ToolActivity.tool_activity_event(call[:name], call, result, registry: tools, surface: surface)
      { output: "[#{call[:name]}] #{result}", activity: activity }
    end

    # The ids of +conversation+'s outputs the session's pins hold (the
    # working-set pins of +context+'s session, read now).
    def pinned_ids(conversation, context)
      WorkingSet.pinned_ids(conversation, pins: context.working_set_pins, cwd: context.cwd)
    end

    # A tool call's payload dump (the call, its result, its error): the
    # debug level only, tagged with the model it came from.
    def dump_log(event, payload, model:, **fields)
      return unless Log.level?(:debug)

      Log.debug(:model, event, payload: payload, model: model, **fields)
    end
  end
end
