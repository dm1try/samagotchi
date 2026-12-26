# frozen_string_literal: true

require_relative "../iteration_limit"
require_relative "backend"
require_relative "model_result"
require_relative "errors"
require_relative "usage"
require_relative "openai_chat"
require_relative "anthropic_wire"
require_relative "native_tool_normalizer"
require_relative "refusal_memo"
require_relative "chat_thinking"
require_relative "chat_wire"
require_relative "stream_drops"
require_relative "stray_tool_call"
require_relative "../tool_host"
require_relative "../hooks/payloads"
require_relative "../answer_display"
require_relative "../answer_refs"
require_relative "../block_fix/stamp"
require_relative "../cut"
require_relative "../cut_policy"
require_relative "../degrade"
require_relative "../stream_event"
require_relative "../context_status"
require_relative "../context_window"
require_relative "../context_note"
require_relative "../reply_for"
require_relative "../tool_output_cut"
require_relative "../task_transcript"
require_relative "../tool_runner"
require_relative "../tool_response"
require_relative "../tool_ids"
require_relative "../tool_declarations"
require_relative "../tools/tool_surface"
require_relative "../tool_loads"
require_relative "../vision_context"
require_relative "../llm_context_apply"
require_relative "../llm_context_pass"
require_relative "../llm_context_view"
require_relative "../llm_context_side"
require_relative "../log"
require_relative "../reprefill_meter"
require_relative "../empty_answer_retry"
require_relative "../steer"
require_relative "../reasoning_history"
require_relative "../turn_note"
require_relative "../message_time"
require_relative "../thinking"

module Samagotchi
  module LLM
    # The chat loop: the model gets the conversation as chat messages plus
    # function schemas, and calls tools natively. Each iteration is one
    # streamed request through the adapter (OpenAIChat) built from the
    # accumulated conversation; tool calls run through ToolRunner (the same
    # events, hooks and veto as the native loop) and their results go back as
    # tool messages, until the model answers without a tool call or
    # max_iterations is reached.
    #
    # Stream events match the native loop's: :generation_started (with the
    # context window), :generation_chunk per delta, :generation_completed,
    # :generation_retrying, the tool-call events and :pending_input_merged,
    # and :thinking_dropped after a preserved-thinking recovery
    # (#settle_dropped_thinking!).
    # A chunk carries `thinking:` (reasoning deltas), `text:` (answer deltas)
    # and `content:` (both, like native raw content) plus the raw `payload:`.
    #
    # Cancel closes the request's socket (LLM::HTTP), so it works on any
    # thread; the text streamed so far is kept, marked [interrupted].
    class ChatLoop < ModelBackend
      include LLM::StreamDrops
      include ChatThinking
      include ChatWire

      # The line after an answer an OpenAI-compatible host's content filter
      # cut (finish_reason content_filter with text): kept, not asked again.
      FILTERED_MARK = "[cut off by the provider's content filter]"

      attr_accessor :adapter
      # The session every request is for; Engine sets it with the adapter.
      # Goes out as a Session-Id header (OpenAIChat#chat).
      attr_accessor :session_id
      # The effective model's host's client (EffectiveModel#client): what
      # #context_window probes on a local host (a llama.cpp /props) and what
      # a request's re-prefill is counted against. Engine sets it with the
      # adapter (Engine#backend_for, under its chat backend mutex, from any
      # thread a model switch runs on); nil until then (no probe).
      attr_accessor :client
      # The last counted request (ContextStatus#last_count), carried to the
      # next turn's tracker: its first estimate counts the tool schemas the
      # chars leave out, so the ctx value doesn't dip at each turn's start.
      attr_accessor :last_count

      # @param kernel [KernelLoop] its ToolHost runs the tools; it strips thoughts
      # @param reprefill [ReprefillMeter, nil] the re-prefill baseline its
      #   requests count against (the Engine's, shared with its KernelLoop;
      #   its own by default)
      # @param adapter [OpenAIChat, nil] the host to talk to; Engine sets it
      #   per turn for the effective model's host
      # @param stable_length [#call, nil] text → the length of the system
      #   prompt's part every session shares (SystemPrompt#stable_length), or nil
      # @param sleeper [#call, nil] waits the given seconds before a dropped
      #   stream's step is asked again (specs pass one that doesn't sleep)
      # @param context [TurnContext, nil] the turn its helpers read before any
      #   #complete (a bench building wire messages); a run's replaces it
      def initialize(kernel:, reprefill: nil, adapter: nil, stable_length: nil, sleeper: nil, context: nil)
        @kernel = kernel
        @tool_host = kernel.tool_host
        @reprefill = reprefill || ReprefillMeter.new
        @turn_context = context
        @adapter = adapter
        @stable_length = stable_length
        @sleeper = sleeper || ->(seconds) { sleep(seconds) }
        # What a host refused per model, for this loop's (the worker's)
        # life: :reasoning_history, :thinking, :sampling.
        @refusals = RefusalMemo.new
      end

      def provider = :chat

      # +reasoning_since+ (ModelBackend#complete): the resumed run's start,
      # the Run's own start then (Run#initialize, #reasoning_boundary).
      # +wipe_tally+ (ModelBackend#complete): the previous turn's count on a
      # step-limit Continue; nil starts a fresh count.
      # +context+: the run's turn (TurnContext, Engine#generate's): its
      # settings are what the requests send, its tool calls run in it; a
      # bare loop's (#turn_context) when none is given.
      def complete(messages:, max_iterations: IterationLimit::DEFAULT, on_stream_event: nil, cancel_controller: nil,
                   model_name: nil, max_tool_output_chars: nil, pending_input: nil, reasoning_since: nil, wipe_tally: nil,
                   context: nil)
        raise ArgumentError, "ChatLoop has no adapter" unless @adapter

        @turn_context = context if context
        conversation = Array(messages).map(&:dup)
        Run.new(self, conversation, on_stream_event, cancel_controller, model_name, pending_input,
                start: reasoning_since, wipe_tally: wipe_tally)
           .call(max_iterations: max_iterations || 1, cap: ToolOutputCut.max_chars(max_tool_output_chars))
      rescue StandardError, Interrupt => e
        # A failure, or a Ctrl-C (its calls answered: ToolResponse.run_batch),
        # carries the conversation so far for the Engine to keep.
        FailedTurn.attach(e, conversation && plain(conversation))
        @tool_host.llm_context_overflow.note!(e)
        raise
      end

      # Tool definitions for the request: the schemas the native prompts are
      # rendered from (the turn's ToolSurface: what it declares), with the
      # chat-only enums and closed parameters. On an adapter that loads
      # tools for +model+ (#loads_tools?, asked per request: a refusal turns
      # it off mid-turn), every tool the session reaches but doesn't declare
      # follows, deferred (ToolSurface#deferred_for: +conversation+, the
      # request's, names the ones it loaded); never without a declared one.
      def tool_definitions(conversation = nil, model: nil)
        declared = ToolDeclarations.chat_schemas(surface.schemas).map do |schema|
          { type: "function", function: schema.slice(:name, :description, :parameters) }
        end
        return declared if declared.empty? || !loads_tools?(model)

        declared + deferred_tools(conversation).map do |tool|
          { type: "function", function: { name: tool.name, description: tool.description, parameters: tool.schema },
            defer_loading: true }
        end
      end

      # The tools a request on a host that loads tools declares deferred
      # (ToolSurface#deferred_for).
      def deferred_tools(conversation) = surface.deferred_for(conversation)

      # The turn's ToolSurface (#turn_context's).
      # @return [Tools::ToolSurface]
      def surface = Tools::ToolSurface.of(turn_context)

      # Whether the adapter takes tools it doesn't declare up front for
      # +model+ (AnthropicMessages#loads_tools?); OpenAIChat doesn't.
      def loads_tools?(model)
        @adapter&.loads_tools?(model.to_s)
      end

      # Whether the adapter takes a mid-conversation tool change for +model+
      # (AnthropicMessages#tool_changes?: a plugin's ctx.load_tools, ToolLoads).
      def tool_changes?(model)
        @adapter&.tool_changes?(model.to_s)
      end

      def tools = @tool_host.tools

      # The TurnContext of the run in progress, else of the last run
      # (#complete's context:); before any, the one it was built with, else a
      # context of the tool host's own settings and a surface of its tools
      # built now (a bare loop, Tools::ToolSurface.bare). Read on the turn's thread only.
      # @return [TurnContext]
      def turn_context
        @turn_context || Tools::ToolSurface.bare(TurnContext.none(settings: @tool_host.turn_settings), tools)
      end

      # The turn's LLM::TurnSettings (#turn_context's).
      def settings = turn_context.settings

      # The turn's LLM context layers (TurnContext#llm_context_layers).
      def llm_context_layers = turn_context.llm_context_layers

      # The turn's LLM context strategy (LLMContextStrategy::Resolved), nil
      # when none was resolved.
      def llm_context = settings&.llm_context

      # The request's re-prefilled tokens on the loop's meter, against this
      # loop's host (#client): ReprefillMeter#tokens.
      def reprefilled_tokens(model, **) = @reprefill.tokens(model, client: @client, **)

      # A request is about to go out on this loop's host: ReprefillMeter#sending.
      def sending(model, iteration, &) = @reprefill.sending(model, client: @client, iteration: iteration, &)

      # The LLMContextView under the turn's strategy (LLMContextView.for).
      def llm_context_view = LLMContextView.for(llm_context)

      # The strategy's own edits before a request and at turn end
      # (LLMContextApply.apply!), under the turn's strategy and model name.
      def apply_llm_context!(conversation, **)
        LLMContextApply.apply!(conversation, llm_context, model: settings&.model_name, overflow: @tool_host.llm_context_overflow.for_apply(**), **)
      end

      # The pending overflow flag after a +response+ (LLMContextOverflow#succeeded!).
      def request_succeeded!(response, window)
        @tool_host.llm_context_overflow.succeeded!(response.finish_reason, { total_tokens: response.usage&.total_tokens }, window, exceeded: response.window_exceeded)
      end

      # The session's pending overflow flag, the tool host's (LLMContextOverflow).
      def llm_context_overflow = @tool_host.llm_context_overflow

      # The running turn, for forget_outputs (ToolHost#llm_context_turn).
      def llm_context_turn=(turn)
        @tool_host.llm_context_turn = turn
      end

      # The turn's ReasoningHistory level (the turn's settings); drop
      # without settings, and for a +model+ whose host refused it
      # (#reasoning_history_refused!). An adapter that sends its blocks back
      # (#replays_content?) is floored at turn: the running run's thinking
      # blocks always go back (a tool loop with thinking needs the last
      # assistant turn's), whatever the level says.
      def reasoning_history(model = nil)
        level = model && @refusals.refused?(:reasoning_history, model) ? :drop : settings&.reasoning_history
        level ||= :drop
        level == :drop && replays_content? ? :turn : level
      end

      # Whether the adapter sends a model entry's saved blocks back verbatim
      # (AnthropicMessages); the OpenAI wire doesn't.
      def replays_content? = @adapter&.replays_content?

      # The host refused +model+'s reasoning sent back: send none from now on
      # (this worker's lifetime, as #thinking_refused!).
      def reasoning_history_refused!(model)
        @refusals.remember(:reasoning_history, model)
      end

      # The turn's VisionContext (its settings'), or nil.
      def vision = settings.vision

      # The turn's configured price (its settings'), or nil.
      def price = settings&.price

      # The turn's request parameters (its settings').
      def sampling = settings.sampling || {}

      # The turn's thinking level (its settings').
      def thinking = settings.thinking || Thinking::DEFAULT

      # One generation's options: default.max_tokens as max_tokens (the
      # adapter's own default, OpenRouter's, otherwise), the thinking fields
      # under the sampling (a sampling key wins, chat_template_kwargs merges
      # per sub-key), the empty-answer retry's temperature on top, then every
      # null dropped at any depth (a sampling null means "don't send it").
      # A +model+ whose host refused a sampling field (#sampling_refused!)
      # gets none of SAMPLING_KEYS.
      def request_options(retry_generation: false, model: nil)
        max_tokens = Samagotchi::Config.max_tokens
        options = deep_merge(thinking_fields(model), sampling)
        options = { max_tokens: max_tokens }.merge(options) if max_tokens
        options = EmptyAnswerRetry.sampling(options) if retry_generation
        options = options.except(*SAMPLING_KEYS) if model && @refusals.refused?(:sampling, model)
        deep_compact(options)
      end

      # The fields a sampling refusal (BadRequest#sampling_refused?) drops.
      SAMPLING_KEYS = %i[temperature top_p top_k].freeze

      # The host refused a sampling field for +model+: send none of
      # SAMPLING_KEYS from now on (this worker's lifetime, as #thinking_refused!).
      def sampling_refused!(model)
        @refusals.remember(:sampling, model)
      end

      def strip_model_thought(text) = @kernel.strip_model_thought(text)

      def tool_runner
        @tool_runner ||= ToolRunner.new(@tool_host, window: ->(run_settings) { context_window(run_settings&.model_name, run_settings) })
      end

      # The window for +model+: the loop's client (#client) probes the server
      # it points at (a local llama.cpp answers /props), then the host's model list, the model's
      # or host's window_tokens, config, env and the default. A remote
      # provider has no /props to probe. +run_settings+: the LLM::TurnSettings
      # whose window_setting counts (the turn's by default).
      def context_window(model, run_settings = settings)
        Degrade.call(:model, "context_window_unresolved") do
          client = @adapter.remote? ? nil : @client
          ContextWindow.resolve(client: client, model: model, adapter: @adapter, setting: run_settings&.window_setting)
        end
      end

      # The tool host's generation guard for the turn (ToolHost#guard_generation).
      def guard_generation = @tool_host.guard_generation(turn_context)

      # A hook failing must not break the turn (as in ToolRunner): logged.
      def fire_hook(name, event)
        Degrade.call(:hooks, "hook_fire_failed", hook: name) { @tool_host.hooks&.fire(name, event) }
      end

      # Removes the replayed thinking blocks a response's ThinkingDrop
      # names (AnthropicWire.block_identity) from the model entries'
      # anthropic_content: the edit the provider made for that request, so
      # the next one is valid as it is. Each changed entry is replaced in
      # place, at its index (the Run, ContextStatus and the LLM context
      # turn hold the array and its indexes); one left with no blocks loses
      # the key. +thinking+ (the text the UIs show) stays.
      # @return [Integer] the blocks removed
      def settle_dropped_thinking!(conversation, identities)
        wanted = Array(identities)
        removed = 0
        conversation.each_with_index do |entry, index|
          blocks = entry[:anthropic_content]
          next unless blocks.is_a?(Array)

          kept = blocks.reject { |block| (identity = AnthropicWire.block_identity(block)) && wanted.include?(identity) }
          next if kept.size == blocks.size

          removed += blocks.size - kept.size
          conversation[index] = kept.empty? ? entry.except(:anthropic_content) : entry.merge(anthropic_content: kept)
        end
        removed
      end

      # A system entry's tools a plugin loaded ({add:, by:}; ToolLoads).
      TOOL_CHANGE = ToolLoads::KEY

      # The shape the engine persists: role and content (parts stay an
      # Array), plus a model turn's tool_calls and thinking (the host's
      # reasoning, sent back as #wire_messages says), a result's tool_call_id, the image
      # refs of a user message or a tool result, a prompt's turn_id, its
      # client_id (its sender, never sent) and its Verify/Revise anchors (Engine, never sent), an opening's opening_id
      # (TurnFlow#abort_continue!'s reason line, never sent) and a wake turn's report's turn_start (Steer, never sent), and a plugin tool result's tool_params and tool_labels
      # (the live row's params line and label, never sent back), an
      # edit/write result's tool_diffs (never sent), an empty-answer
      # note's marker (TurnNote.empty, never sent), and an answer's display
      # and display_refs (AnswerDisplay, AnswerRefs; never sent), a
      # find_tools result's loaded names and a tool change's TOOL_CHANGE
      # (sent only to a wire that loads tools), and an entry's wall time
      # (MessageTime::KEY, display-only, never sent).
      #
      # The rule: a saved message field the wire needs must be listed here
      # (a key below, or one of the lists it reads: ContextNote::KEYS,
      # Speaker::AUTHOR_KEYS, ToolResponse::SAVED_KEYS). This rebuilds every
      # kept message, earlier turns' included, from these keys alone: an
      # unlisted field is gone from the saved history once its turn ends,
      # so the next request reads that message without it and the chat
      # wires' prompt prefix breaks (a visitor opener's +source+ header,
      # say). spec/llm/chat_loop_saved_keys_spec.rb fails on such a field.
      def plain(conversation)
        conversation.map do |entry|
          content = entry[:content].is_a?(Array) ? entry[:content] : entry[:content].to_s
          message = { role: entry[:role], content: content }
          message[:tool_calls] = entry[:tool_calls] if entry[:tool_calls].is_a?(Array) && !entry[:tool_calls].empty?
          message[:tool_call_id] = entry[:tool_call_id] if entry[:tool_call_id]
          message[:images] = entry[:images] if entry[:images].is_a?(Array) && !entry[:images].empty?
          message[:turn_id] = entry[:turn_id] if entry[:turn_id]
          # Its sender (never sent): a reload's origin label and agent mark.
          message[:client_id] = entry[:client_id] if entry[:client_id].is_a?(String)
          message[:opening_id] = entry[:opening_id] if entry[:opening_id].is_a?(String)
          message[:turn_start] = true if entry[:turn_start] == true
          # The task a `!` line became (never sent).
          message[TaskTranscript::SHELL_KEY] = entry[TaskTranscript::SHELL_KEY] if entry[TaskTranscript::SHELL_KEY].is_a?(String)
          message[:verify] = entry[:verify] if entry[:verify].is_a?(Hash)
          message[:revises] = entry[:revises] if entry[:revises].is_a?(Hash)
          # An opener's surface (ReplyFor) and the line baked from it, which the wire reads.
          message[ReplyFor::MESSAGE_KEY] = entry[ReplyFor::MESSAGE_KEY] if entry[ReplyFor::MESSAGE_KEY].is_a?(Hash)
          message[ReplyFor::LINE_KEY] = entry[ReplyFor::LINE_KEY] if entry[ReplyFor::LINE_KEY].is_a?(String)
          message[:thinking] = entry[:thinking] if entry[:thinking].is_a?(String) && !entry[:thinking].empty?
          message[:anthropic_content] = entry[:anthropic_content] if entry[:anthropic_content].is_a?(Array)
          ToolResponse::SAVED_KEYS.each { |key| message[key] = entry[key] if entry[key] }
          message[TurnNote::RETRY_NUDGE] = true if TurnNote.retry_nudge?(entry)
          marker = TurnNote.empty_answer(entry)
          message[TurnNote::EMPTY_ANSWER] = marker if marker
          failure = TurnNote.failure(entry)
          message[TurnNote::FAILED_KEY] = failure[:summary] if failure
          message[TurnNote::KEPT_KEY] = failure[:kept] if failure&.dig(:kept)
          message[AnswerDisplay::KEY] = entry[AnswerDisplay::KEY] if entry[AnswerDisplay::KEY]
          message[AnswerRefs::KEY] = entry[AnswerRefs::KEY] if entry[AnswerRefs::KEY]
          message[BlockFix::STAMP] = entry[BlockFix::STAMP] if entry[BlockFix::STAMP]
          ContextNote::KEYS.each { |key| message[key] = entry[key] if entry.key?(key) }
          Speaker::AUTHOR_KEYS.each { |key| message[key] = entry[key] if entry[key] }
          message[ToolResponse::LOADED] = entry[ToolResponse::LOADED] if entry[ToolResponse::LOADED].is_a?(Array)
          message[TOOL_CHANGE] = entry[TOOL_CHANGE] if entry[TOOL_CHANGE].is_a?(Hash)
          message[MessageTime::KEY] = entry[MessageTime::KEY] if entry[MessageTime::KEY]
          message
        end
      end

      private

      def deep_merge(base, over)
        base.merge(over) { |_key, a, b| a.is_a?(Hash) && b.is_a?(Hash) ? deep_merge(a, b) : b }
      end

      def deep_compact(hash)
        hash.each_with_object({}) do |(key, value), out|
          next if value.nil?

          out[key] = value.is_a?(Hash) ? deep_compact(value) : value
        end
      end

      # One turn's state: the conversation, the stream sink and tool
      # activity.
      class Run
        # Messages' refusal; OpenAI's content filter, a refusal only when
        # it left no text (else the text stays, marked FILTERED_MARK).
        REFUSAL = "refusal"
        FILTERED = "content_filter"

        # +start+: where the run a step-limit Continue resumes started (nil:
        # this run starts at the conversation's end).
        def initialize(loop, conversation, on_stream_event, cancel_controller, model_name, pending_input, start: nil,
                       wipe_tally: nil)
          @loop = loop
          @conversation = conversation
          @on_stream_event = on_stream_event
          @cancel_controller = cancel_controller
          @model_name = model_name
          @pending_input = pending_input
          # Where the reasoning this run sends back starts
          # (ChatLoop#reasoning_boundary): its own replies', a resumed run's
          # too, fixed for the run; a steer it merges doesn't move it.
          @reasoning_start = ReasoningHistory.run_start(conversation, start || conversation.length)
          @tool_activity = []
          @empty_retry = EmptyAnswerRetry.new
          # A reply that was only a tool call the host could not read is asked
          # for once, whatever retry.empty_answer says (a bug fix, not a
          # preference), at the same retry temperature.
          @stray_retry = EmptyAnswerRetry.new(limit: 1)
          # The empty generations, never saved: the UIs draw the turn's
          # steps from them (ModelResult#empty_steps).
          @empty_steps = []
          # Set as the run goes: the last response's refusal, the context
          # window the last request was sized for, that request's text and
          # image estimates, whether a refused reasoning is being asked
          # again without it, and whether a preserved-thinking recovery
          # settled nothing once already.
          @refusal = nil
          @window = nil
          @request_chars = nil
          @request_image_tokens = nil
          @without_reasoning = false
          @recovery_repeated = false
          # The names the last request declared deferred.
          @deferred = []
          @context = ContextStatus.new(conversation: conversation, llm_context: loop.llm_context,
                                       last_count: loop.last_count, surface: loop.turn_context.surface)
          # The run's turn: its tool calls run in it.
          @turn_context = loop.turn_context
          loop.llm_context_turn = LLMContextForget::Turn.new(conversation: conversation, context: @context,
                                                             emit: method(:emit), turn_id: @turn_context.id,
                                                             tally: wipe_tally)
          @pass = LLMContextPass.new(conversation, @context, overflow: loop.llm_context_overflow, emit: method(:emit),
                                                             apply: loop.method(:apply_llm_context!))
        end

        def call(max_iterations:, cap:)
          last_text = ""
          exhausted = true
          max_iterations.times do |index|
            iteration = index + 1
            return canceled(iteration, @cancel_controller.reason) if @cancel_controller&.cancelled?

            inject_pending_input(iteration)
            response, partial, thought = generate(iteration)
            return canceled(iteration, response, partial, thought) if partial

            if response.cut
              outcome = after_cut(iteration, response)
              next if outcome == :retry

              return outcome
            end

            last_text = @loop.strip_model_thought(response.text)
            # A provider's refusal (or its content filter) ends the turn here:
            # tool calls that came with it are not run.
            @refusal = refusal_of(response, last_text)
            stopped = @refusal || response.finish_reason.to_s == FILTERED
            # The budget is for two in a row: a real tool call in between means
            # the model recovered, and a slip later in a long turn gets its own retry.
            @stray_retry = EmptyAnswerRetry.new(limit: 1) unless response.tool_calls.empty?

            if response.tool_calls.empty? || stopped
              # A refusal is no answer, never asked again; text it streamed
              # before is not kept as one. A filtered answer's text stays,
              # marked as cut by the filter.
              last_text = "" if @refusal
              last_text = "#{last_text}\n#{FILTERED_MARK}" if !@refusal && response.finish_reason.to_s == FILTERED
              # Only whitespace is no answer either (as in the native loop).
              empty = last_text.strip.empty?
              # A reply that is nothing but a tool call the host could not
              # read (LLM::StrayToolCall) is no answer either. Checked here,
              # before the append, so the bad text never enters the history:
              # the retry's prompt is the same conversation plus one note, and
              # nothing is guessed from the block. (:generation_completed and
              # :after_generation have already seen the text, as they do for
              # every step; the UIs lose the streamed text with the
              # :generation_retrying below.)
              stray = empty || stopped ? nil : LLM::StrayToolCall.shape(last_text)
              retry_stray = stray && @stray_retry.left? && !@cancel_controller&.cancelled?
              if stray
                Log.warn(:model, "generation_malformed", iteration: iteration, shape: stray,
                                                    finish_reason: response.finish_reason,
                                                    served_model: response.model,
                                                    retried: retry_stray,
                                                    payload: LLM::StrayToolCall.tail(last_text))
                unless retry_stray
                  # A Stop that lands on the first stray reply is not the second
                  # one in a row: the retry is off because the turn is stopping.
                  # Cancelled means cancelled, not a failed turn.
                  return canceled(iteration, @cancel_controller.reason) if @cancel_controller&.cancelled?

                  # The second one in a row is no answer and runs no tool: the
                  # turn fails, and its earlier steps stay (FailedTurn's
                  # partial conversation, as for any provider error here).
                  @stray_retry.drop_nudge!(@conversation)
                  host = host_label
                  raise LLM::MalformedGeneration.new("#{host}: the reply came back as a #{stray} block the host " \
                                                    "could not read, twice in a row; nothing was run", host: host)
                end
              end
              # A Stop that lands on an empty reply is no empty answer either:
              # nothing more is asked because the turn is stopping. (A refusal
              # the Stop landed on stays what the provider said.)
              return canceled(iteration, @cancel_controller.reason) if empty && !stopped && @cancel_controller&.cancelled?

              # Kept before a merge too: the model answers the merged line
              # knowing what it just said.
              @conversation << with_thinking({ role: "model", content: last_text }, response) unless empty || stray
              retry_empty = empty && !stopped &&
                            @empty_retry.retry_empty?(iteration: iteration, cancelled: @cancel_controller&.cancelled?,
                                                      finish_reason: response.finish_reason,
                                                      used_tokens: response.usage&.total_tokens, window_tokens: @window&.tokens)
              # An empty answer or a stray call that will be retried is no
              # answer site: a plugin's steer joins the retry instead of being
              # dropped, and queued input (a user's line, a steer) goes in
              # place of the nudge.
              next if inject_pending_input(iteration, answer: retry_empty || retry_stray ? nil : last_text)

              # An empty answer (content "" + stop, seen from a remote host)
              # ends the turn with no text: the UIs show their notice. A stray
              # reply's text goes to the steps too, so a reload of the turn
              # can show what the model wrote and did not get run.
              @empty_steps << with_thinking({ role: "model", content: empty ? "" : last_text }, response) if empty || retry_stray
              # Nothing of this reply is the turn's answer: a run that runs
              # out of steps at the retry reports no answer, not the block.
              last_text = "" if empty || retry_stray
              next if retry_empty && nudge_empty_answer(iteration, response)
              next if retry_stray && nudge_stray_call(iteration, response, stray)

              exhausted = false
              break
            end

            # The calls are kept with the turn (even with no text) so the next
            # request, and a resumed session, can pair them with their results.
            @conversation << with_thinking({ role: "model", content: last_text,
                                             tool_calls: response.tool_calls.map { |call| { id: call.id, name: call.name, arguments: call.arguments } } },
                                           response)
            last_text = ""
            dispatch(response.tool_calls, iteration, cap)
          end
          result(last_text, exhausted: exhausted)
        end

        private

        # A provider's refusal as ModelResult#refusal ({category:} when its
        # stop_details name one): finish reason refusal, or content_filter
        # with no visible +text+.
        def refusal_of(response, text)
          reason = response.finish_reason.to_s
          return nil unless reason == REFUSAL || (reason == FILTERED && text.strip.empty?)

          details = response.stop_details
          category = details["category"] if details.is_a?(Hash)
          category.to_s.strip.empty? ? {} : { category: category.to_s }
        end

        # The hidden nudge before the next generation (EmptyAnswerRetry),
        # which runs at the retry temperature. Returns true.
        def nudge_empty_answer(iteration, response)
          @empty_retry.nudge!(@conversation, TurnNote.empty_retry,
                              emit: method(:emit), iteration: iteration, finish_reason: response.finish_reason,
                              thinking_chars: response.reasoning.to_s.length)
        end

        # The hidden nudge before the retry of a reply that was only a tool
        # call (LLM::StrayToolCall). The step's streamed text is void, so the
        # stream events say so first (:generation_retrying with restarted,
        # what TurnAccumulator and the web already honour), then the note goes
        # on the tail (:empty_answer_retry with malformed, the "malformed
        # answer" line the UIs know) and the next request runs at the retry
        # sampling. Returns true.
        def nudge_stray_call(iteration, response, shape)
          emit(type: :generation_retrying, iteration: iteration, restarted: true, shape: shape)
          @stray_retry.nudge!(@conversation, TurnNote.malformed_retry,
                              emit: method(:emit), iteration: iteration, malformed: true, shape: shape,
                              finish_reason: response.finish_reason, thinking_chars: response.reasoning.to_s.length)
        end

        # The host a failure is blamed on: the adapter's own name, the model
        # when the adapter has none.
        def host_label
          name = @loop.adapter.host_name
          name.to_s.strip.empty? ? @model_name.to_s : name.to_s
        end

        # A cut generation (CutPolicy): a Stop after it ends the turn as
        # any cancel, the turn going on is :retry, the hook ending is the
        # turn's result.
        def after_cut(iteration, response)
          outcome = CutPolicy.decide(cut: response.cut, cancel_controller: @cancel_controller, empty_retry: @empty_retry,
                                     conversation: @conversation, iteration: iteration, emit: method(:emit),
                                     inject: -> { inject_pending_input(iteration) },
                                     finish_reason: response.finish_reason,
                                     thinking_chars: response.reasoning.to_s.length)
          return canceled(iteration, @cancel_controller.reason) if outcome.stopped?
          return :retry if outcome.again?

          canceled(iteration, :hook)
        end

        # The host's reasoning, kept on the model message as +thinking+ for
        # the web turn block's reload (the whole of it, as the live block
        # shows), and sent back to the model as ChatLoop#wire_messages says
        # (reasoning_history). A wire that sends its blocks back keeps them
        # as +anthropic_content+ (ChatResponse#provider_content: string
        # keys, as received, so a resumed session sends the same bytes).
        # Every reply built from a response comes through here, so it is
        # also where a reply gets its wall time (MessageTime::KEY).
        def with_thinking(message, response)
          MessageTime.stamp(message, MessageTime.now)
          reasoning = response.reasoning.to_s
          message = message.merge(thinking: reasoning) unless reasoning.strip.empty?
          blocks = response.provider_content
          blocks.is_a?(Array) && !blocks.empty? ? message.merge(anthropic_content: blocks) : message
        end

        # One streamed request. Returns [response, nil], or [reason, partial
        # text] when it was cancelled.
        def generate(iteration)
          window = @window = @loop.effort_window(@model_name, iteration)
          prepare_request(iteration, window)
          # Before the generation starts: a hook that waits (a question)
          # isn't the generation's time, and a Stop there leaves none started.
          @loop.guard_generation
          @loop.fire_hook(:before_generation, Hooks::Payloads.before_generation(iteration: iteration))
          return [@cancel_controller.reason, "", ""] if @cancel_controller&.cancelled?

          # The retry of an empty answer, or of a reply that was only a tool
          # call, runs at the retry temperature.
          retry_generation = @empty_retry.take_sampling! || @stray_retry.take_sampling!
          emit(type: :generation_started, iteration: iteration, context_window_tokens: window&.tokens,
               context_window_source: window&.source, price: @loop.price&.to_h)
          streamed = +""
          thought = +""
          generation_controller = nil
          response = with_generation do |controller|
            generation_controller = controller
            # One count for the step: an ask-again without reasoning or
            # thinking fields doesn't get drops of its own.
            drops = LLM::StreamDrops::DropCount.new(0, 0)
            trimmed = false
            begin
              ask_step(iteration, retry_generation) { request_with_drops(iteration, retry_generation, streamed, thought, drops, controller) }
            rescue BadRequest => e
              # Too long: once per step, with the waiting trims applied. It
              # is around the whole ask, so an overflow of an ask-again
              # without a refused field is retried too, and the retry may
              # have a field refused.
              raise unless trim_after_overflow(iteration, e, controller, trimmed)

              trimmed = true
              streamed.clear
              thought.clear
              prepare_request(iteration, window, line: false)
              retry
            end
          rescue RequestCancelled
            raise unless generation_controller&.cancelled? && !@cancel_controller.cancelled?

            return cut_response(iteration, thought, generation_controller.detail || Cut.new)
          end
          @loop.request_succeeded!(response, window)
          @loop.emit_mapped_thinking(@model_name, retry_generation: retry_generation) { |event| emit(event) }
          dropped = settle_thinking_drop(iteration, response.thinking_drop)
          record_context_status(response.usage, window)
          emit(type: :generation_completed, iteration: iteration, content_length: response.text.length,
               thinking_chars: response.reasoning.to_s.length, served_model: response.model,
               served_provider: response.provider, requested_model: @model_name, finish_reason: response.finish_reason,
               out: response.usage&.out, **(response.usage&.draft_fields || {}),
               **(response.usage&.cache_fields || {}), **reprefill_field(response.usage),
               **(dropped.positive? ? { thinking_dropped: dropped } : {}))
          dump_response(response, iteration)
          sent = AnswerDisplay.strip_all(LLMContextView.side(@conversation)).map(&:dup).freeze
          @loop.fire_hook(:after_generation, Hooks::Payloads.after_generation(iteration: iteration, response: response.text, messages: sent))
          [response, nil]
        rescue RequestCancelled => e
          [e.reason, streamed, thought]
        end

        # The step's request (+ask+), asked again without a field its host
        # refused.
        def ask_step(iteration, retry_generation, &ask)
          yield
        rescue BadRequest => e
          # A wire that replays its blocks sends them under the turn floor
          # anyway: asking again without reasoning would resend the same body.
          if e.sampling_refused? && sampling_sent?(retry_generation) then without_sampling(iteration, e, ask)
          elsif refused?(e) && reasoning_sent? && !@loop.replays_content? then without_reasoning(iteration, e, ask)
          elsif thinking_refused?(e) then without_thinking(iteration, e, ask)
          else raise
          end
        end

        # A request refused as too long: the waiting trims go in
        # (LLMContextPass#after_overflow), unless a cancel came with it, or
        # the step was +trimmed+ and asked again already.
        def trim_after_overflow(iteration, error, generation_controller, trimmed)
          return false unless error.context_overflow?

          @loop.raise_if_cancelled(@cancel_controller, generation_controller)
          !trimmed && @pass.after_overflow(error, iteration: iteration)
        end

        # A response the adapter got by dropping replayed thinking blocks
        # (ChatResponse#thinking_drop): those blocks leave the stored
        # entries (before this step adds its own, whatever its finish
        # reason), and :thinking_dropped says how many. A drop that settles
        # nothing (the same blocks again: they were settled, then came back)
        # is logged once per run. Returns the blocks dropped.
        def settle_thinking_drop(iteration, drop)
          return 0 unless drop && !drop.identities.empty?

          count = drop.identities.size
          if @loop.settle_dropped_thinking!(@conversation, drop.identities).zero? && !@recovery_repeated
            @recovery_repeated = true
            Log.info(:model, "thinking_recovery_repeated", model: @model_name.to_s, how: drop.how.to_s, blocks: count)
          end
          emit(type: :thinking_dropped, iteration: iteration, count: count, how: drop.how)
          count
        end

        # The request's re-prefilled tokens (ChatLoop#reprefilled_tokens).
        def reprefill_field(usage)
          return {} unless usage&.source == :server

          tokens = @loop.reprefilled_tokens(@model_name, prompt: usage.prompt_tokens, cached: usage.cached_tokens)
          tokens ? { reprefill_tokens: tokens } : {}
        end

        # The request runs under the generation's own controller (the turn
        # controller's child), so a plugin's stop_generation cuts it alone.
        def with_generation(&)
          return yield(nil) unless @cancel_controller

          @cancel_controller.generation(&)
        end

        # The empty response of a cut generation: its spinners close as any
        # generation's (finish_reason stopped, stopped_by the bundle); no
        # after_generation (there is no answer to see), and no usage (the
        # stream never sent its last chunk).
        def cut_response(iteration, thought, cut)
          emit(type: :generation_completed, iteration: iteration, content_length: 0, thinking_chars: thought.length,
               requested_model: @model_name, finish_reason: "stopped", stopped_by: cut.by, stop_reason: cut.reason, out: nil)
          response = ChatResponse.new(text: "", reasoning: thought, tool_calls: [], usage: nil, finish_reason: "stopped",
                                      cut: cut)
          [response, nil]
        end

        def request(iteration, retry_generation, streamed, thought, generation_controller, streamed_any = nil)
          definitions = @loop.tool_definitions(@conversation, model: @model_name)
          @deferred = definitions.filter_map { |tool| tool.dig(:function, :name) if tool[:defer_loading] }
          messages = @loop.wire_messages(@conversation, since: @reasoning_start, reasoning: reasoning_level)
          @loop.sending(@model_name, iteration) { @loop.request_prefix(messages, definitions, @model_name) }
          @loop.adapter.chat(
            messages: messages, tools: definitions, model: @model_name,
            cancel_controller: generation_controller || @cancel_controller, session_id: @loop.session_id,
            options: @loop.request_options(retry_generation: retry_generation, model: @model_name),
            on_delta: lambda { |content:, reasoning:, payload:|
              streamed << content
              thought << reasoning
              event = { type: :generation_chunk, iteration: iteration, content: reasoning + content, text: content,
                        thinking: reasoning, payload: payload }
              # A tool call streaming: a steer doesn't cut it (Engine#cut_for_steer).
              tool_call = @loop.adapter.tool_call_delta?(payload)
              event[:tool_call] = true if tool_call
              streamed_any&.call if !content.to_s.empty? || !reasoning.to_s.empty? || tool_call
              emit(event)
            },
            on_retry: ->(**retry_event) { emit({ type: :generation_retrying, iteration: iteration }.merge(retry_event)) }
          )
        end

        # A dropped stream (LLM::HTTP raises RetryExhausted once a stream
        # that already showed something fails, where a retry would repeat
        # output; StreamStalled, one that went quiet past
        # stream_idle_timeout, is one) is asked again here, from the same
        # conversation, up to MAX_STREAM_DROPS times per step (fewer under a
        # smaller retry.max; none with 0), after the transport's backoff: the
        # partial reply is dropped and the step restarts. A refusal or a first-token timeout
        # fails as before, and a cancel (before or during the wait) never
        # retries. +count+ (a DropCount) carries on across calls for one
        # step.
        def request_with_drops(iteration, retry_generation, streamed, thought, count, generation_controller)
          streamed_any = false
          request(iteration, retry_generation, streamed, thought, generation_controller, -> { streamed_any = true })
        rescue RetryExhausted => e
          # A cancel that landed as the stream dropped ends the turn canceled,
          # not failed, whatever the drop's count.
          @loop.raise_if_cancelled(@cancel_controller, generation_controller)

          count.requests += e.attempts.to_i
          limit = @loop.stream_drop_limit(LLM::StreamDrops::MAX_STREAM_DROPS)
          if count.drops >= limit || !streamed_any
            raise if count.requests == e.attempts.to_i

            raise e.recounted(count.requests)
          end

          count.drops += 1
          attempt = count.drops
          streamed.clear
          thought.clear
          delay = @loop.generation_retry_delay(attempt)
          # restarted: the step's streamed chunks so far are void (the UIs
          # and the Bridge's TurnAccumulator drop them).
          emit(type: :generation_retrying, iteration: iteration, attempt: attempt, max_retries: limit,
               next_delay: delay, error_class: e.class.name, error_message: e.message, status: nil, restarted: true)
          @loop.wait_retry(delay, @cancel_controller, generation_controller)
          retry
        rescue ProviderError => e
          # Another failure (a 503, a refusal) after earlier requests this
          # step: its count takes theirs in.
          count.requests += e.attempts.to_i
          e.attempts = count.requests
          raise
        end

        # A 400 about reasoning (not a missing-tools, image or context error).
        def refused?(error)
          error.reasoning_refused? && !error.is_a?(VisionUnsupported) && !error.tools_unsupported? &&
            !error.context_overflow?
        end

        # #refused?, for a request that carried thinking fields.
        def thinking_refused?(error) = refused?(error) && !@loop.thinking_fields(@model_name).empty?

        # Whether this step's request sends reasoning back.
        def reasoning_sent?
          !@without_reasoning && @loop.reasoning_chars(@conversation, since: @reasoning_start, reasoning: reasoning_level).positive?
        end

        # The level this step's request sends reasoning back under: none
        # while it is asked again without (#without_reasoning).
        def reasoning_level = @without_reasoning ? :drop : @loop.reasoning_history(@model_name)

        # The host refused a request that sent reasoning back: ask the step
        # again without it. When that goes through, the model sends none from
        # now on. When it is refused too, the thinking fields may be what the
        # host refuses: #without_thinking asks a third time (still without
        # reasoning; a later step sends it again, so a host that refuses
        # only the thinking fields keeps it).
        def without_reasoning(iteration, error, ask)
          @without_reasoning = true
          response = begin
            ask.call
          rescue BadRequest => e
            raise unless thinking_refused?(e)

            return without_thinking(iteration, e, ask)
          end
          @loop.reasoning_history_refused!(@model_name)
          emit(type: :reasoning_history_refused, iteration: iteration, model: @model_name,
               level: @loop.reasoning_history, detail: error.detail)
          response
        ensure
          @without_reasoning = false
        end

        # Whether this step's request sends a sampling field.
        def sampling_sent?(retry_generation)
          options = @loop.request_options(retry_generation: retry_generation, model: @model_name)
          SAMPLING_KEYS.any? { |key| options.key?(key) }
        end

        # Once per model: asked again without the sampling fields (the
        # thinking fields stay: an effort level with the empty-answer
        # retry's temperature keeps thinking on).
        def without_sampling(iteration, error, ask)
          @loop.sampling_refused!(@model_name)
          emit(type: :sampling_refused, iteration: iteration, model: @model_name, detail: error.detail)
          ask.call
        end

        # Once per model: asked again without the thinking fields.
        def without_thinking(iteration, error, ask)
          @loop.thinking_refused!(@model_name)
          emit(type: :thinking_refused, iteration: iteration, host: host_label, model: @model_name,
               level: @loop.sent_thinking, detail: error.detail)
          ask.call
        end

        # Before a request, as the native loop (LLMContextPass): the
        # strategy's edits the apply rule lets through, the :context_status,
        # the model's own line. The estimate counts the conversation's text
        # and tool calls, not the tool schemas (the server's count does).
        def prepare_request(iteration, window, line: true)
          measured = @pass.prepare(iteration: iteration, window: window, line: line) { measure_request }
          @request_chars = measured.chars
          @request_image_tokens = measured.image_tokens
        end

        # The conversation's text as the request carries it, through the
        # LLMContextView (a stub counts, not the output it stands for):
        # contents (a parts list's text parts), the tool calls'
        # names and arguments, and the reasoning sent back; and its images.
        # @return [LLMContextPass::Measure]
        def measure_request
          sent = @loop.llm_context_view.messages(@conversation)
          # The reasoning of the entries sent: none of a left-out step, none
          # of a stubbed answer (the view's copies carry no thinking).
          chars = LLMContextView.chars(sent) + @loop.reasoning_chars(sent, since: @reasoning_start, reasoning: reasoning_level)
          LLMContextPass::Measure.new(chars: chars, image_tokens: ImagePlan.sent_tokens(sent, @loop.vision))
        end

        # The server's counts for this request (prompt + answer): the status
        # line's value, and where the next estimate starts. Without them the
        # estimate stays.
        def record_context_status(usage, window)
          return unless usage.source == :server

          counts = @context.capture({ "usage" => { "prompt_tokens" => usage.prompt_tokens,
                                                   "completion_tokens" => usage.completion_tokens } })
          @context.generation_done(counts, prompt_chars: @request_chars.to_i, image_tokens: @request_image_tokens.to_i,
                                           window: window)
          @loop.last_count = @context.last_count || @loop.last_count
        end

        # The model's answer at debug level, as the native loop dumps its
        # raw response (the tool calls and results come through the tool
        # host's dispatch dumps).
        def dump_response(response, iteration)
          return unless Log.level?(:debug)

          thinking = response.reasoning.to_s
          text = thinking.empty? ? response.text.to_s : "<thinking>\n#{thinking}\n</thinking>\n#{response.text}"
          calls = Array(response.tool_calls).map(&:name)
          Log.debug(:model, "response", payload: text, model: @model_name, iteration: iteration,
                                        served_model: response.model, tool_calls: calls.empty? ? nil : calls.join(","))
        end

        # Each call's result goes on the conversation as it finishes, paired
        # with its call (ToolResponse.single: the capped output), with the
        # next id (ToolIds).
        def dispatch(tool_calls, iteration, cap)
          log_direct_deferred(tool_calls)
          calls = tool_calls.map { |tool_call| NativeToolNormalizer.normalize(tool_call) }
          # The batch's ids before it runs (each run's events carry its own):
          # the same as one next id per result as it lands
          # (spec/tool_ids_pin_spec.rb).
          ids = ToolIds.next_ids(@conversation, calls.size)
          runs = ToolResponse.run_batch(@loop.tool_runner, calls, context: @turn_context, iteration: iteration, emit: method(:emit),
                                                                  on_stream_event: @on_stream_event, cap: cap, ids: ids) do |run, index|
            @conversation << ToolResponse.single(run, tool_call_id: tool_calls[index].id, ids: [ids[index]])
          end
          @tool_activity.concat(ToolResponse.activities(runs))
        end

        # A call of a tool the last request declared deferred: whether the
        # conversation had loaded it (how well a load leads to a direct
        # call, and how often the model calls one it only read about).
        def log_direct_deferred(tool_calls)
          direct = tool_calls.map { |call| call.name.to_s } & @deferred
          return if direct.empty?

          loaded = Tools::DeferredTools.loaded_names(@conversation)
          direct.each { |name| Log.info(:turn, "tool_direct_deferred", tool: name, loaded: loaded.include?(name)) }
        end

        # Queued input at an iteration boundary (Steer.inject!). Returns true
        # when there was any.
        def inject_pending_input(iteration, answer: nil)
          Steer.inject!(@conversation, @pending_input, iteration: iteration, emit: method(:emit),
                                                       cancel_controller: @cancel_controller, answer: answer)
        end

        # The text streamed before the cancel stays, marked [interrupted],
        # as the native loop's salvage does; the reasoning this generation
        # streamed rides along on the message (with_thinking's key).
        def canceled(iteration, reason, partial = "", thinking = "")
          emit(type: :generation_cancelled, iteration: iteration, reason: reason, stopped_by: @cancel_controller&.stopped_by)
          visible = @loop.strip_model_thought(partial.to_s).strip
          unless visible.empty?
            message = { role: "model", content: "#{visible}\n[interrupted]", interrupted: true,
                        MessageTime::KEY => MessageTime.iso(MessageTime.now) }
            thought = thinking.to_s
            message[:thinking] = thought unless thought.strip.empty?
            @conversation << message
          end
          conversation = @loop.plain(@conversation)
          conversation.last[:interrupted] = true unless visible.empty?
          ModelResult.new(text: "", conversation: conversation, canceled: true,
                          cancellation_reason: reason, tool_activity: @tool_activity,
                          context_status: @context.display)
        end

        def result(text, exhausted:)
          # The model answered: the staged edits reach the session now (a
          # turn that ran out of steps is mid-task; they wait).
          @loop.apply_llm_context!(@conversation, moment: :turn_end, emit: method(:emit)) unless exhausted
          ModelResult.new(text: text, conversation: @loop.plain(@conversation), exhausted: exhausted,
                          tool_activity: @tool_activity, empty_steps: @empty_steps, empty_retries: @empty_retry.attempts,
                          context_status: @context.display, refusal: (@refusal unless exhausted))
        end

        def emit(event)
          StreamEvent.emit(@on_stream_event, event, failure: "stream_event_callback_failed")
        end
      end
      private_constant :Run
    end
  end
end
