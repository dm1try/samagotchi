# frozen_string_literal: true

require "forwardable"
require_relative "iteration_limit"
require_relative "model_profile"
require_relative "tool_call_parser"
require_relative "config"
require_relative "context_status"
require_relative "context_window"
require_relative "prompt"
require_relative "prompt_literal_guard"
require_relative "token_usage"
require_relative "client"
require_relative "llm/errors"
require_relative "degrade"
require_relative "log"
require_relative "empty_answer_retry"
require_relative "cut"
require_relative "cut_policy"
require_relative "thinking"
require_relative "hooks"
require_relative "steer"
require_relative "stream_event"
require_relative "reasoning_history"
require_relative "thought_stream_splitter"
require_relative "tools/builtins"
require_relative "reprefill_meter"
require_relative "tool_output_cut"
require_relative "tool_runner"
require_relative "tool_response"
require_relative "tool_ids"
require_relative "llm_context_view"
require_relative "llm_context_side"
require_relative "llm_context_pass"
require_relative "llm_context_forget"
require_relative "llm_context_notice"
require_relative "answer_display"
require_relative "block_fix/stamp"
require_relative "message_time"
require_relative "llm/model_result"
require_relative "llm/turn_settings"
require_relative "llm/stream_drops"
require_relative "tool_host"

module Samagotchi
  # The KernelLoop drives the model ↔ tool interaction cycle.
  #
  # Flow:
  #   1. Format the conversation using the active profile and call llama.cpp.
  #   2. Parse the response for tool-call blocks in the profile's format.
  #   3. Dispatch each tool call, collect results.
  #   4. Inject results as a tool_response message and repeat from step 1.
  #   5. Stop when the model emits no tool calls or max_iterations is reached.
  #
  # Supports multiple model profiles:
  #   - Gemma 4: <|tool_call>call:NAME{params}<tool_call|>
  #   - Qwen 3.6: <tool_call><function=NAME><parameter=KEY>VALUE</parameter></function></tool_call>
  class KernelLoop
    include LLM::StreamDrops

    # The built-in tool classes (Tools::Builtins registers them).
    TOOLS = Tools::Builtins::CLASSES

    QWEN_INCOMPLETE_TOOL_CALL_RECOVERY_LIMIT = 2
    # How much of a malformed generation's end the warning keeps.
    MALFORMED_TAIL_CHARS = 400
    QWEN_INCOMPLETE_TOOL_CALL_RECOVERY_PROMPT = "Continue the previous assistant message by finishing the open <tool_call> XML block. Output only the remaining XML needed to complete the tool call."

    # @param tool_host [ToolHost, nil] what runs its tools and holds its
    #   turn (the Engine's, shared with its ChatLoop); its own by default,
    #   built with +client+, +model_name+, +model_key+ and +services+
    #   (ToolHost.new's)
    # @param reprefill [ReprefillMeter, nil] the re-prefill baseline its
    #   requests count against (the Engine's, shared with its ChatLoop; its
    #   own by default)
    # @param sleeper [#call, nil] waits the given seconds before a dropped
    #   stream's step is asked again (specs pass one that doesn't sleep)
    def initialize(tool_host: nil, client: nil, profile: nil, model_name: nil, model_key: nil, services: nil, reprefill: nil, sleeper: nil)
      @tool_host = tool_host || ToolHost.new(client: client, model_name: model_name, model_key: model_key, services: services)
      @sleeper = sleeper || ->(seconds) { sleep(seconds) }
      @reprefill = reprefill || ReprefillMeter.new
      @profile = profile ? ModelProfile.normalize(profile) : ModelProfile.from_model_name(turn_settings.model_name)
      # Where @profile came from, as /stats shows it (a Resolution's label
      # once the Engine resolves one, see #use_profile!).
      @profile_source = profile ? "given" : "name"
    end

    # @return [ToolHost] what runs this loop's tools (ChatLoop's too, in an Engine)
    attr_reader :tool_host

    extend Forwardable

    def_delegators :@tool_host, :services, :hooks, :tools, :reminder_store, :guardrail_gate, :llm_context_overflow,
                   :client, :client=, :model_key, :tool_output_window, :guard_generation, :turn_settings,
                   :llm_context_turn, :llm_context_turn=, :dispatch_tool_call, :own_context

    def attach(services, reprefill: nil)
      @reprefill = reprefill if reprefill
      @tool_host.attach(services)
    end

    # @return [Hash, nil] ContextStatus#last_count, for the next turn's first estimate
    attr_accessor :last_count

    # @return [ModelProfile] the active prompt profile
    attr_reader :profile

    # @return [Integer, nil] the llama.cpp slot (`id_slot`) the last
    #   request of the last run streamed from; nil when the server named
    #   none or no request was made
    attr_reader :last_slot

    # Run the conversation loop and return the final model response plus
    # resumable conversation state when execution stops at max_iterations.
    #
    # @param messages       [Array<Hash>]        conversation so far ({role:, content:});
    #   a stopped run resumes from its result's #conversation
    # @param max_iterations [Integer]            safety cap on tool-call rounds
    # @param on_stream_event [Proc, nil]         optional callback for generation events
    # @param cancel_controller [CancellationController, nil] optional cancellation source
    # @param model_name [String, nil]            optional per-run model override
    # @param max_tool_output_chars [Integer, nil] per-output char cap on what
    #   the model gets back and the :tool_call_completed event's `output:`
    #   (nil → max_tool_output_chars)
    # @param pending_input [#call, nil]  optional drain proc returning
    #   Array<String> of user steering messages queued while the turn runs.
    #   Drained at iteration boundaries (llama.cpp's /completion cannot accept
    #   steering mid-stream); drained lines merge into ONE user message appended
    #   at the conversation tail (prefix KV cache preserved) and a
    #   :pending_input_merged stream event is emitted.
    # @param reasoning_since [Integer, nil] a step-limit Continue's: where the
    #   run it resumes started in +messages+; that run's model messages keep
    #   their thought blocks (#prepare_conversation), as within one run. nil:
    #   every earlier thought is stripped.
    # @param wipe_tally [LLMContextForget::Tally, nil] a step-limit Continue's
    #   previous turn count; nil starts a fresh count.
    # @param context [TurnContext] the run's turn (Engine#generate's); a
    #   bare kernel's own (ToolHost#own_context) by default. Its settings take the
    #   run's model name: this run's own copy, never published.
    # @return [LLM::ModelResult] final visible response with continuation metadata
    def run(messages, max_iterations: IterationLimit::DEFAULT, on_stream_event: nil, cancel_controller: nil, model_name: nil, max_tool_output_chars: nil, pending_input: nil,
            reasoning_since: nil, wipe_tally: nil, context: @tool_host.own_context)
      settings = context.settings || LLM::TurnSettings.none
      @tool_host.context = context.with(settings: settings.with(model_name: completion_model_name(model_name)))
      @last_slot = nil
      turn = start_turn(messages, on_stream_event: on_stream_event, cancel_controller: cancel_controller,
                                  pending_input: pending_input, cap: ToolOutputCut.max_chars(max_tool_output_chars),
                                  reasoning_since: reasoning_since, wipe_tally: wipe_tally)

      max_iterations.times do |iteration_index|
        turn.iteration = iteration_index + 1
        outcome = iterate(turn)
        return outcome if outcome.is_a?(LLM::ModelResult)
        next unless outcome == :answer

        turn.answered = true
        break
      rescue Client::RequestCancelled => e
        emit(turn, type: :generation_cancelled, iteration: turn.iteration, reason: e.reason,
                   stopped_by: turn.cancel_controller&.stopped_by)
        return cancelled_result(turn.conversation, tool_activity: turn.tool_activity, reason: e.reason,
                                                   partial_assistant_text: turn.buffer,
                                                   streamed_thinking: turn.streamed_thinking)
      end
      finish(turn)
    rescue StandardError, Interrupt => e
      # A failure, or a Ctrl-C, carries the conversation so far: the
      # Engine keeps the turn's finished iterations.
      LLM::FailedTurn.attach(e, turn && duplicate_conversation(turn.conversation))
      @tool_host.llm_context_overflow.note!(e)
      raise
    end

    # Use a resolved profile (ModelProfile::Resolution) from now on,
    # whatever model name later runs carry.
    def use_profile!(resolution)
      @profile = resolution.profile
      @profile_source = resolution.label
    end

    private

    # ── One turn (#run) ────────────────────────────────────────────────────────

    # One run's state, threaded through its steps: the conversation, the
    # context tracker, its LLMContextPass and the retry budget, the tool activity, the visible
    # text streamed so far (salvaged on a cancel), the Qwen recovery state,
    # the prefill, and what the caller gave.
    Turn = Struct.new(:conversation, :context, :empty_retry, :tool_activity, :buffer, :streamed_thinking, :qwen_attempts,
                      :qwen_partial, :prefill, :pending_tool_calls, :model_name, :pending_input, :on_stream_event,
                      :cancel_controller, :cap, :emit, :iteration, :empty_steps, :ended_empty, :malformed_retried,
                      :uncached_next, :answered, :pass, keyword_init: true)
    # One request: the prompt and its images as sent, the images' token
    # estimate, and the window it was measured against.
    Request = Struct.new(:prompt, :images, :image_tokens, :window, :prefill, keyword_init: true)
    # One generation: the response (nil when cut), the Cut that stopped it
    # (an empty one when nothing said why), this generation's own server
    # counts, the model the server named, the
    # thinking it streamed, and why it stopped (llama.cpp's finish
    # reason, Client.finish_reason_from; nil when not named),
    # and its prompt-cache counts (the largest seen: they come cumulative),
    # and where its visible text starts in the turn's buffer; +usage_before+:
    # the context tracker's counts before it.
    Generation = Struct.new(:response, :cut, :usage, :served_model, :streamed_thinking, :finish_reason, :cache,
                            :buffer_mark, :usage_before, keyword_init: true)
    private_constant :Turn, :Request, :Generation

    def start_turn(messages, on_stream_event:, cancel_controller:, pending_input:, cap:, reasoning_since: nil, wipe_tally: nil)
      conversation = prepare_conversation(messages, keep_thought_from: ReasoningHistory.run_start(messages, reasoning_since))
      context = ContextStatus.new(conversation: conversation, llm_context: turn_settings.llm_context,
                                  last_count: @last_count, surface: @tool_host.context.surface)
      emit = ->(event) { emit_stream_event(on_stream_event, event) }
      @tool_host.llm_context_turn = LLMContextForget::Turn.new(conversation: conversation, context: context, emit: emit,
                                                               turn_id: @tool_host.context.id, tally: wipe_tally)
      Turn.new(
        conversation: conversation, context: context,
        empty_retry: EmptyAnswerRetry.new, empty_steps: [], tool_activity: [], buffer: +"", streamed_thinking: +"",
        qwen_attempts: 0, qwen_partial: nil,
        # Qwen with thinking off: an empty thought after the cue, so the model
        # answers at once; on, an open one where the server's template has
        # it. Kept in the turn's model messages, so each tool-loop prompt
        # starts with what the server already has cached.
        prefill: native_prefill(turn_settings.thinking || Thinking::DEFAULT),
        pending_tool_calls: false, model_name: turn_settings.model_name, pending_input: pending_input,
        on_stream_event: on_stream_event, cancel_controller: cancel_controller, cap: cap,
        emit: emit,
        pass: LLMContextPass.new(conversation, context, overflow: @tool_host.llm_context_overflow, emit: dumping_status(emit),
                                                        apply: @tool_host.method(:apply_llm_context!))
      )
    end

    # +emit+, with a :context_status in the debug log too.
    def dumping_status(emit)
      lambda { |event|
        emit.call(event)
        dump_log("context_status", event[:status], iteration: event[:iteration], bucket: event[:bucket]) if event[:type] == :context_status
      }
    end

    # The text after the cue for +level+ (Thinking.native), set once per
    # turn. Only qwen36 with thinking on asks the server's template whether
    # it opens a thought: the /props answer the profile and the window
    # probes cached (no template, as a router's own /props or a failed
    # probe: no open thought, the prompt as before).
    def native_prefill(level)
      opens = @profile&.name == "qwen36" && level != :off && Thinking.opens_thought?(model_props)
      Thinking.native(level, @profile, opens_thought: opens).prefill
    end

    def model_props
      Degrade.call(:model, "server_props_unreadable") do
        @tool_host.client.respond_to?(:server_props) ? @tool_host.client.server_props(model: turn_settings.model_name) : nil
      end
    end

    # One iteration. Returns :next, :answer (the turn ends), or the turn's
    # result (it ended cancelled).
    def iterate(turn)
      inject_pending_input!(turn)
      request = prepare_request(turn)
      # A before_generation hook's ctx.conversation edit is sent by this
      # request: the prompt is formatted again (the ChatLoop builds its
      # request after the hook); so it is for the overflow retry.
      generation = generate(turn, request) { |line: true| request = prepare_request(turn, line: line) }
      return after_cut(turn, generation) if generation.cut
      if (reason = parser.malformed(generation.response))
        return after_malformed(turn, generation, reason)
      end

      turn.conversation << { role: "model", content: request.prefill + generation.response.to_s,
                             MessageTime::KEY => MessageTime.iso(MessageTime.now) }
      # Profile-specific parse (incl. Qwen unterminated-block recovery); the
      # returned fragment (non-nil only for Qwen) is fed back on the next
      # iteration if the model opened a tool-call block it did not close.
      calls, turn.qwen_partial = parser.parse_with_recovery(callable_text(request, generation), turn.qwen_partial)
      calls = calls.map { |call| PromptLiteralGuard.restore_call(call, profile: @profile) }
      return after_text(turn, request, generation) if calls.empty?

      dispatch_calls(turn, calls)
    end

    # The reply's text the tool-call parse reads: with a closed thought
    # (Qwen's </think>, the prefill's open thought included), what is left
    # without its thought blocks, so a call the model only thought about
    # neither runs nor asks for a recovery (the UIs show it as thinking).
    # A thought never closed stays: a model that writes its call there
    # still has it run. The model message keeps the whole reply.
    def callable_text(request, generation)
      response = generation.response.to_s
      close = @profile.thought_close
      full = request.prefill + response
      return response unless close && full.include?(close)

      strip_thought_blocks(full)
    end

    # The prompt for this iteration, after the context check (LLMContextPass).
    # +line+: false for a request asked again (LLMContextPass#prepare).
    def prepare_request(turn, line: true)
      window = ContextWindow.resolve(client: @tool_host.client, model: turn.model_name, setting: turn_settings.window_setting)
      measured = turn.pass.prepare(iteration: turn.iteration, window: window, line: line) { measure_prompt(turn) }
      # The prefill the prompt ended with (none where Gemma's turn goes on
      # after a tool response), worked out on what the view sends (a
      # left-out step may end the turn's steps): the model message keeps it.
      prefill = Prompt.prefill_for(measured.sent, @profile, turn.prefill)
      Request.new(prompt: measured.prompt, images: measured.images, image_tokens: measured.image_tokens, window: window, prefill: prefill)
    end

    # The conversation as the prompt sends it now.
    # @return [LLMContextPass::Measure]
    def measure_prompt(turn)
      vision = turn_settings.vision
      sent = llm_context_view.messages(turn.conversation)
      prompt, images = Prompt.format_with_images(sent, profile: @profile, vision: vision, prefill: turn.prefill)
      # No image went in (a profile with no image template sends lines): none counted.
      image_tokens = images.empty? ? 0 : ImagePlan.sent_tokens(sent, vision)
      LLMContextPass::Measure.new(chars: prompt.length, image_tokens: image_tokens, prompt: prompt, images: images, sent: sent)
    end

    # One streamed request, under the generation's own controller: a
    # plugin's stop_generation cuts it alone, and the turn goes on (a cut).
    # A request the host refuses as too long is asked once more when trims
    # were waiting (the block formats it again, with them applied).
    # Ends with its :generation_completed (and, unless cut, the
    # after_generation hook).
    def generate(turn, request)
      # Before the generation starts: a hook that waits (a question) isn't
      # the generation's time, and a Stop there leaves none started.
      @tool_host.guard_generation(@tool_host.context)
      edits = wipe_batches
      fire_hook(:before_generation, Hooks::Payloads.before_generation(iteration: turn.iteration)) if @tool_host.hooks
      raise Client::RequestCancelled, turn.cancel_controller.reason if turn.cancel_controller&.cancelled?

      # The hook edited the turn's copy (a plugin's batch): the block
      # formats the prompt again.
      request = yield if block_given? && wipe_batches != edits

      # Each ask splits its own stream (run_generation rebuilds the
      # splitter), so one that ended inside a thought or a tool call doesn't
      # leave the next one "inside" it.
      emit(turn, type: :generation_started, iteration: turn.iteration, context_window_tokens: request.window.tokens,
                 context_window_source: request.window.source, profile: @profile.name, profile_source: @profile_source,
                 price: turn_settings.price&.to_h)
      # This generation's own server counts (the run-long ones in the
      # context tracker can be an earlier one's), and the thinking it
      # streamed, for the log (a stuck thinking generation shows as
      # thinking_chars=N content_length=…).
      generation = Generation.new(usage: nil, served_model: nil, streamed_thinking: 0, buffer_mark: turn.buffer.length,
                                  usage_before: turn.context.server_usage)
      # A cancel salvages only this generation's thinking: the earlier
      # steps' is on their own messages already.
      turn.streamed_thinking = +""
      # Only the retry of a malformed generation skips the prompt cache.
      uncached = turn.uncached_next
      turn.uncached_next = false
      # The empty-retry sampling is taken once per step, before any ask: a
      # drop's restart and the overflow retry must still carry the nudge's
      # 0.6 (as ChatLoop does), not lose it when request_sampling is asked
      # again. One request count for the step too.
      sampling = turn.empty_retry.request_sampling(turn_settings.sampling)
      count = LLM::StreamDrops::DropCount.new(0, 0)
      trimmed = false
      generation.response = with_generation(turn.cancel_controller) do |generation_controller|
        # Its own begin: the cancel the rescue may raise is the block's
        # rescue's to catch (a cut), which a sibling rescue's wouldn't be.
        begin
          run_generation(turn, request, generation, generation_controller, sampling, count, uncached)
        rescue LLM::BadRequest => e
          raise unless trim_after_overflow(turn, e, generation_controller, trimmed)

          trimmed = true
          restart_generation(turn, generation)
          request = yield(line: false)
          retry
        end
      rescue Client::RequestCancelled
        raise unless cut?(generation_controller, turn.cancel_controller)

        generation.cut = generation_controller.detail || Cut.new
        nil
      end
      generation.cut ? cut_generation(turn, generation) : completed_generation(turn, request, generation)
      generation
    end

    # A request refused as too long: the waiting trims go in
    # (LLMContextPass#after_overflow), unless a cancel came with it, or
    # the step was +trimmed+ and asked again already.
    def trim_after_overflow(turn, error, generation_controller, trimmed)
      return false unless error.context_overflow?

      raise_if_cancelled(turn.cancel_controller, generation_controller)
      !trimmed && turn.pass.after_overflow(error, iteration: turn.iteration)
    end

    # The step starts over: what it streamed so far is void, its text, its
    # thinking and its counts (the context tracker's too).
    def restart_generation(turn, generation)
      turn.buffer.slice!(generation.buffer_mark..)
      turn.streamed_thinking = +""
      turn.context.server_usage = generation.usage_before
      generation.usage = nil
      generation.cache = nil
      generation.served_model = nil
      generation.finish_reason = nil
      generation.streamed_thinking = 0
    end

    # One generation's request, asking again on a mid-stream drop (LLM::HTTP
    # raises RetryExhausted once a stream that already showed something
    # fails, where a retry would repeat output; StreamStalled, one that went
    # quiet past stream_idle_timeout, is one) up to MAX_STREAM_DROPS
    # times after the transport's backoff: the partial reply is dropped and
    # the step restarts from the same conversation, as generation_retrying
    # with restarted: true. A cancel (before or during the wait) never
    # retries; a refusal or a first-token timeout fails as before.
    # +sampling+ and +count+ (a DropCount) are the step's.
    def run_generation(turn, request, generation, generation_controller, sampling, count, uncached)
      # Each ask splits its own stream: a drop mid tool call (or mid
      # thinking) leaves the splitter inside that block, so rebuilding it
      # keeps the restarted stream's prose in the right lane.
      stream_splitter = ThoughtStreamSplitter.for_profile(@profile)
      # The prompt's prefill is the reply's start: an open thought there
      # streams as thinking. What the seed itself splits into is the
      # prompt's, not shown.
      stream_splitter.feed(request.prefill) unless request.prefill.empty?
      # Each ask starts with streamed_any = false, but once any chunk of
      # this ask is shown it stays shown: a held-back partial marker after
      # real text must not clear it, or the drop below won't ask again.
      streamed_any = false
      unless uncached
        head = turn.conversation.first&.dig(:content)
        @reprefill.sending(turn.model_name, client: @tool_host.client, iteration: turn.iteration) { RequestPrefix.native(prompt: request.prompt, head: head) }
      end
      request_generation(
        request.prompt,
        generation_controller: generation_controller,
        cancel_controller: turn.cancel_controller,
        model_name: turn.model_name,
        sampling: sampling,
        cache_prompt: !uncached,
        on_chunk: lambda { |chunk|
          # Shown the way ChatLoop counts it: anything that split into
          # text or thinking was shown (a tool-call delta counts too, even
          # though its bytes are dropped from both lanes). stream_chunk runs
          # for every chunk (it splits the stream and emits the chunk event);
          # streamed_any is sticky — once shown it stays shown, so a
          # held-back partial marker after real text doesn't clear it.
          streamed_any = true if stream_chunk(turn, generation, stream_splitter, chunk)
        },
        on_retry: lambda { |retry_event|
          # The retry streams from the start: its counts replace these.
          generation.usage = nil
          generation.cache = nil
          generation.streamed_thinking = 0
          turn.streamed_thinking = +""
          generation.finish_reason = nil
          turn.emit.call({ type: :generation_retrying, iteration: turn.iteration }.merge(retry_event)) if turn.on_stream_event
        },
        images: request.images
      )
    rescue LLM::RetryExhausted => e
      # A cancel that landed as the stream drops ends the turn canceled,
      # not failed, whatever the drop's count.
      raise_if_cancelled(turn.cancel_controller, generation_controller)

      count.requests += e.attempts.to_i
      limit = stream_drop_limit(LLM::StreamDrops::MAX_STREAM_DROPS)
      if count.drops >= limit || !streamed_any
        raise if count.requests == e.attempts.to_i

        raise e.recounted(count.requests)
      end

      count.drops += 1
      attempt = count.drops
      # restarted: the step's streamed chunks so far are void (the UIs and
      # the Bridge's TurnAccumulator drop them); the same prompt goes
      # again from where the step started.
      restart_generation(turn, generation)
      delay = generation_retry_delay(attempt)
      emit(turn, type: :generation_retrying, iteration: turn.iteration, attempt: attempt, max_retries: limit,
                 next_delay: delay, error_class: e.class.name, error_message: e.message, status: nil, restarted: true)
      wait_retry(delay, turn.cancel_controller, generation_controller)
      retry
    rescue LLM::ProviderError => e
      # Another failure (a 503, a refusal) after earlier requests this
      # step: its count takes theirs in.
      count.requests += e.attempts.to_i
      e.attempts = count.requests
      raise
    end

    # Whether the chunk showed anything: a delta that split into text or
    # thinking was shown, and a tool-call delta too (its bytes are dropped
    # from both lanes, but it still counts). run_generation reads this to
    # decide whether a dropped stream actually streamed its partial reply.
    def stream_chunk(turn, generation, stream_splitter, chunk)
      split = stream_splitter.feed(chunk[:content])
      shown = !split[:text].to_s.empty? || !split[:thinking].to_s.empty? || split[:tool]
      generation.usage = turn.context.capture(chunk[:payload]) || generation.usage
      note_cache_counts(generation, chunk[:payload])
      # llama.cpp names the loaded model in the stream's last payload.
      named = chunk[:payload]["model"] if chunk[:payload].is_a?(Hash)
      generation.served_model = named if named.is_a?(String) && !named.strip.empty?
      slot = chunk[:payload]["id_slot"] if chunk[:payload].is_a?(Hash)
      @last_slot = slot if slot.is_a?(Integer)
      generation.finish_reason = chunk[:finish_reason] if chunk[:finish_reason]
      turn.buffer << split[:text]
      turn.streamed_thinking << split[:thinking].to_s
      generation.streamed_thinking += split[:thinking].to_s.length
      event = { type: :generation_chunk, iteration: turn.iteration, content: chunk[:content], text: split[:text],
                thinking: split[:thinking], payload: event_payload(chunk[:payload]) }
      # A chunk of a tool call (its bytes are dropped from both lanes): a
      # steer doesn't cut this generation (Engine#cut_for_steer).
      event[:tool_call] = true if split[:tool]
      emit(turn, **event) if turn.on_stream_event
      shown
    end

    # The payload a :generation_chunk event carries: llama.cpp's last chunk
    # echoes the whole rendered prompt, which nothing reads. SSE clients get
    # no payload at all (Bridge::ClientEvent), but the event is still written
    # to the debug log and handed to in-process observers (the ring, which
    # `?raw=1` replays, SessionMetrics, hooks), so the prompt stays out of
    # it (the kernel's own reads keep the full payload).
    def event_payload(payload)
      payload.is_a?(Hash) ? payload.except("prompt") : payload
    end

    # The payload's prompt-cache counts, kept as the largest seen.
    def note_cache_counts(generation, payload)
      counts = TokenUsage.from_payload(payload)
      return unless counts

      cache = generation.cache ||= { prompt: 0, cached: 0, cache_write: 0 }
      cache[:prompt] = [cache[:prompt], counts.prompt_tokens.to_i].max
      cache[:cached] = [cache[:cached], counts.cached_tokens.to_i].max
      cache[:cache_write] = [cache[:cache_write], counts.cache_write_tokens.to_i].max
    end

    def cache_fields(cache) = cache ? TokenUsage.cache_fields(**cache) : {}

    def reprefill_field(model, cache)
      tokens = cache && @reprefill.tokens(model, client: @tool_host.client, prompt: cache[:prompt], cached: cache[:cached])
      tokens ? { reprefill_tokens: tokens } : {}
    end

    # The cut stream's visible text goes with it: the buffer as it was
    # before (the next generation gets a fresh splitter).
    def cut_generation(turn, generation)
      turn.buffer.slice!(generation.buffer_mark..)
      emit(turn, type: :generation_completed, iteration: turn.iteration, content_length: 0,
                 thinking_chars: generation.streamed_thinking, served_model: generation.served_model,
                 requested_model: turn.model_name, finish_reason: "stopped", stopped_by: generation.cut.by,
                 stop_reason: generation.cut.reason)
    end

    def completed_generation(turn, request, generation)
      @tool_host.llm_context_overflow.succeeded!(generation.finish_reason, generation.usage, request.window)
      response = generation.response.to_s
      turn.context.generation_done(generation.usage, prompt_chars: request.prompt.length, image_tokens: request.image_tokens,
                                                     window: request.window)
      @last_count = turn.context.last_count || @last_count
      emit(turn, type: :generation_completed, iteration: turn.iteration, content_length: response.length,
                 thinking_chars: thinking_chars(response, generation.streamed_thinking),
                 served_model: generation.served_model, requested_model: turn.model_name,
                 finish_reason: generation.finish_reason, **cache_fields(generation.cache),
                 **reprefill_field(turn.model_name, generation.cache))
      dump_log("response", generation.response, iteration: turn.iteration)
      # The after_generation hook (after the model returns, before the tool
      # parse), with a read-only copy of the conversation as sent.
      return unless @tool_host.hooks

      sent = AnswerDisplay.strip_all(LLMContextView.side(turn.conversation)).map(&:dup).freeze
      fire_hook(:after_generation, Hooks::Payloads.after_generation(iteration: turn.iteration, response: generation.response, messages: sent))
    end

    # A cut generation (CutPolicy): a Stop after it raises as any cancel,
    # the turn going on is :next, the hook ending is the turn's result.
    def after_cut(turn, generation)
      cut = generation.cut
      outcome = CutPolicy.decide(cut: cut, cancel_controller: turn.cancel_controller, empty_retry: turn.empty_retry,
                                 conversation: turn.conversation, iteration: turn.iteration, emit: turn.emit,
                                 inject: -> { inject_pending_input!(turn) },
                                 finish_reason: "stopped", thinking_chars: generation.streamed_thinking)
      raise Client::RequestCancelled, turn.cancel_controller.reason if outcome.stopped?
      return :next if outcome.again?

      emit(turn, type: :generation_cancelled, iteration: turn.iteration, reason: :hook, stopped_by: cut.by)
      cancelled_result(turn.conversation, tool_activity: turn.tool_activity, reason: :hook, partial_assistant_text: "")
    end

    # A corrupt generation (ToolCallParser#malformed) is no answer and runs
    # no tool: it is logged and dropped, with its streamed text, and the
    # same prompt goes once more without the server's prompt cache (a
    # poisoned cache made it, ggml-org/llama.cpp#27148), shown as the loop
    # asking again. A second one fails the turn. Returns :next.
    def after_malformed(turn, generation, reason)
      response = generation.response.to_s
      # The fields ChatLoop's generation_malformed has too (iteration, served_model,
      # finish_reason, retried, payload); retried is true when this reply is the
      # one asked again, as there.
      Log.warn(:model, "generation_malformed", iteration: turn.iteration, reason: reason, id_slot: @last_slot,
                                               cache_n: generation.cache&.dig(:cached),
                                               served_model: generation.served_model,
                                               finish_reason: generation.finish_reason,
                                               retried: !turn.malformed_retried,
                                               payload: response[-MALFORMED_TAIL_CHARS..] || response)
      turn.buffer.slice!(generation.buffer_mark..)
      if turn.malformed_retried
        label = @tool_host.client.respond_to?(:host_name) && @tool_host.client.host_name ? @tool_host.client.host_name : "llama.cpp"
        raise LLM::MalformedGeneration.new("#{label}: #{reason}, again without the prompt cache; nothing was saved",
                                           host: label)
      end

      turn.malformed_retried = true
      turn.uncached_next = true
      emit(turn, type: :empty_answer_retry, iteration: turn.iteration, attempt: 1, of: 1,
                 finish_reason: generation.finish_reason, malformed: true)
      :next
    end

    # A generation with no tool calls: a Qwen call left open is asked to be
    # finished; an empty answer is asked again (EmptyAnswerRetry: not when
    # a length stop came with the context full); queued input keeps the
    # turn going (the model answers it); else it is the answer. Returns
    # :next or :answer.
    def after_text(turn, request, generation)
      turn.pending_tool_calls = false
      if turn.qwen_partial && turn.qwen_attempts < QWEN_INCOMPLETE_TOOL_CALL_RECOVERY_LIMIT
        turn.qwen_attempts += 1
        turn.conversation << { role: "user", kind: Speaker::RECOVERY_KIND, content: QWEN_INCOMPLETE_TOOL_CALL_RECOVERY_PROMPT,
                               preserve_literals: true }
        return :next
      end

      # The prefill is the reply's start: an open thought it began closes in
      # the response, and the whole block goes from the answer.
      response = request.prefill + generation.response.to_s
      answer = -> { PromptLiteralGuard.restore(strip_thought_blocks(response), profile: @profile) }
      empty = strip_thought_blocks(response.to_s).strip.empty?
      # A Stop that lands on an empty reply is no empty answer: the empty
      # generation goes, as it does below, and the turn ends cancelled.
      if empty && turn.cancel_controller&.cancelled?
        turn.empty_steps << turn.conversation.pop
        raise Client::RequestCancelled, turn.cancel_controller.reason
      end

      retry_empty = empty && turn.empty_retry.retry_empty?(iteration: turn.iteration,
                                                           cancelled: turn.cancel_controller&.cancelled?,
                                                           finish_reason: generation.finish_reason,
                                                           used_tokens: generation.usage&.dig(:total_tokens),
                                                           window_tokens: request.window.tokens)
      # The empty generation goes (its thinking would be sent again and
      # prime the same loop); an empty answer that will be retried is no
      # answer site, so a plugin's steer joins the retry.
      turn.empty_steps << turn.conversation.pop if retry_empty
      # Queued steering keeps the turn going: the model answers the
      # injected message instead of stopping here.
      return :next if inject_pending_input!(turn, answer: retry_empty ? nil : answer)

      # The last one goes too: earlier thinking is stripped from the prompt,
      # so it would be an empty assistant turn there. The UIs draw it from
      # the result's empty_steps.
      if empty && !retry_empty
        turn.empty_steps << turn.conversation.pop
        turn.ended_empty = true
      end
      if retry_empty
        turn.empty_retry.nudge!(turn.conversation, TurnNote.empty_retry,
                                emit: turn.emit, iteration: turn.iteration, finish_reason: generation.finish_reason,
                                thinking_chars: thinking_chars(response.to_s, generation.streamed_thinking))
        return :next
      end
      # The Engine's TurnNote.empty says it all: the spent nudge goes.
      turn.empty_retry.drop_nudge!(turn.conversation) if empty && turn.empty_retry.used?
      :answer
    end

    # The batch runs (ToolResponse) and its results go back as one entry.
    def dispatch_calls(turn, calls)
      turn.qwen_attempts = 0
      turn.qwen_partial = nil
      runs = []
      # The batch's ids before it runs (each run's events carry its own):
      # nothing appends to the conversation during a batch, so they are the
      # ids the entry would get after it (spec/tool_ids_pin_spec.rb).
      ids = ToolIds.next_ids(turn.conversation, calls.size)
      begin
        ToolResponse.run_batch(tool_runner, calls, context: @tool_host.context, iteration: turn.iteration, emit: turn.emit,
                                                   on_stream_event: turn.on_stream_event, cap: turn.cap, ids: ids) { |run, _| runs << run }
      rescue Interrupt
        # A Ctrl-C mid-batch: the entry still answers every call (the
        # finished runs, then run_batch's interrupted ones), for #run to
        # hand on with the conversation.
        turn.conversation << ToolResponse.joined(runs, ids: ids.first(runs.size))
        raise
      end
      turn.tool_activity.concat(ToolResponse.activities(runs))
      # One entry for the batch: the capped outputs joined (ToolResponse.joined),
      # an id per run (ToolIds).
      turn.conversation << ToolResponse.joined(runs, ids: ids.first(runs.size))
      turn.pending_tool_calls = true
      :next
    end

    # The turn's result. It is exhausted only when it stopped on tool
    # results it never answered (so exhausted? alone means resumable?);
    # then the answer shows only its text.
    def finish(turn)
      exhausted = turn.pending_tool_calls && tool_response_turn?(turn.conversation.last)
      # The model answered: the staged edits reach the session now (a turn
      # that ran out of steps, on tool results or on a retry's nudge, is
      # mid-task; they wait).
      @tool_host.apply_llm_context!(turn.conversation, moment: :turn_end, emit: turn.emit) if turn.answered
      # An empty answer left the conversation: an earlier model message
      # isn't this turn's answer.
      output = turn.ended_empty ? "" : strip_thought_blocks(last_model_content(turn.conversation))
      output = parser.strip_tool_calls(output) if exhausted
      LLM::ModelResult.new(
        text: PromptLiteralGuard.restore(output, profile: @profile).to_s,
        conversation: duplicate_conversation(turn.conversation),
        exhausted: exhausted,
        pending_tool_calls: turn.pending_tool_calls,
        tool_activity: turn.tool_activity,
        context_status: turn.context.display,
        empty_steps: turn.empty_steps,
        empty_retries: turn.empty_retry.attempts
      )
    end

    def emit(turn, **event)
      emit_stream_event(turn.on_stream_event, event)
    end

    # Queued input at an iteration boundary (Steer.inject!); +answer+ is a
    # proc, built only on a merge. Returns true when anything was injected.
    def inject_pending_input!(turn, answer: nil)
      Steer.inject!(turn.conversation, turn.pending_input, iteration: turn.iteration, emit: turn.emit,
                                                           cancel_controller: turn.cancel_controller, answer: answer)
    end

    # A failing stream callback (a UI gone) must not break the turn.
    def emit_stream_event(callback, event)
      StreamEvent.emit(callback, event, failure: "stream_event_callback_failed")
    end

    # ── Hook dispatch helper ───────────────────────────────────────────────────

    # Fire a named hook on the registry (if present).
    # Hooks are dispatched synchronously; the event hash is passed by reference
    # so hooks can mutate fields (e.g. :before_tool_call can modify :call).
    def tool_runner
      @tool_runner ||= ToolRunner.new(self)
    end

    def fire_hook(name, event)
      hooks = @tool_host.hooks or return

      # A failing hook must not break the turn.
      Degrade.call(:hooks, "hook_fire_failed", hook: name) { hooks.fire(name, event) }
    end

    # Coerce a value to boolean — handles true/false, nil, and string "true"/"false".
    def truthy?(val) = Tools::Builtins.truthy?(val)

    # The wipe batches of the running turn so far (a hook's edit adds one).
    def wipe_batches = @tool_host.llm_context_turn&.tally&.batches&.size

    # One request, cancelled by +generation_controller+ (the turn's child)
    # when there is one.
    def request_generation(prompt, generation_controller:, cancel_controller:, **)
      kwargs = complete_kwargs(cancel_controller: generation_controller || cancel_controller, **)
      # Behind a turn-end warm-up still running on its slot (PromptWarmup).
      slot = @tool_host.services.warmup&.take_pin(@tool_host.client)
      kwargs[:slot] = slot if slot
      @tool_host.client.complete(prompt, **kwargs)
    end

    # Yields the turn controller's child for one generation (nil without a
    # controller).
    def with_generation(cancel_controller, &)
      return yield(nil) unless cancel_controller

      cancel_controller.generation(&)
    end

    # The generation was cut (stop_generation) and the turn goes on.
    def cut?(generation_controller, cancel_controller)
      generation_controller&.cancelled? && !cancel_controller.cancelled?
    end

    # +sampling+: this request's (EmptyAnswerRetry#request_sampling).
    # +cache_prompt+: false for a malformed generation's retry (only then sent).
    def complete_kwargs(cancel_controller:, model_name: nil, on_chunk: nil, on_retry: nil, images: [], sampling: nil,
                        cache_prompt: true)
      kwargs = {}
      kwargs[:cache_prompt] = false unless cache_prompt
      # Only a request with images names them: a text-only call is unchanged.
      kwargs[:images] = images unless images.empty?
      kwargs[:on_chunk] = on_chunk if on_chunk
      kwargs[:on_retry] = on_retry if on_retry
      kwargs[:cancel_controller] = cancel_controller if cancel_controller
      kwargs[:stop] = @profile.stop_sequences
      max_tokens = Samagotchi::Config.max_tokens
      kwargs[:n_predict] = max_tokens if max_tokens
      resolved_model_name = completion_model_name(model_name)
      kwargs[:model] = resolved_model_name if resolved_model_name
      kwargs[:sampling] = sampling if sampling && !sampling.empty?
      kwargs
    end

    def completion_model_name(override = nil)
      ModelProfile.required_model_name(override)
    end

    def cancelled_result(conversation, tool_activity:, reason:, partial_assistant_text: "", streamed_thinking: "")
      partial = partial_assistant_text.to_s.strip
      conversation = duplicate_conversation(conversation)
      # Salvage the already-streamed visible reply (thought/tool_call lanes
      # were never routed into the buffer, so unterminated tool_call fragments
      # cannot leak) so a follow-up steering message continues with the model's
      # half-finished work in context instead of losing it.
      unless partial.empty?
        message = { role: "model", content: "#{partial}\n[interrupted]", interrupted: true,
                    MessageTime::KEY => MessageTime.iso(MessageTime.now) }
        # The thinking this generation streamed goes with it (the chat loop's
        # with_thinking key, which MessageParts reads and the prompt doesn't):
        # without it, reloading the cut step shows the empty answer it isn't.
        thinking = streamed_thinking.to_s
        message[:thinking] = thinking unless thinking.strip.empty?
        conversation << message
      end
      LLM::ModelResult.new(
        text: "",
        conversation: conversation,
        tool_activity: tool_activity,
        canceled: true,
        cancellation_reason: reason
      )
    end

    # A payload dump (model response, context status): the debug level only,
    # tagged with the model it came from.
    def dump_log(event, payload, **fields)
      return unless Log.level?(:debug)

      Log.debug(:model, event, payload: payload, model: turn_settings.model_name, **fields)
    end

    public

    # The next turn's prompt up to where its user message starts, for the
    # turn-end warm-up (PromptWarmup): +messages+ as the next turn sends
    # them before its prompt (the history under the system head), formatted
    # as #run formats them (through the LLMContextView too), with a
    # stand-in user message cut off at its opener. +llm_context+: the next
    # turn's strategy (LLMContextStrategy::Resolved; the Engine resolves it
    # for the model the next turn runs on, after a /model switch too),
    # else the last turn's. Returns [prompt, images], or nil when the cut
    # isn't found.
    # +vision+: the next turn's VisionContext (the last turn's settings'),
    # else the last run's.
    def warmup_prompt(messages, llm_context: turn_settings&.llm_context, vision: turn_settings.vision)
      conversation = prepare_conversation(messages)
      @tool_host.apply_llm_context!(conversation, llm_context, warmup: true)
      conversation << { role: "user", content: WARMUP_CUT }
      prompt, images = Prompt.format_with_images(llm_context_view(llm_context).messages(conversation),
                                                 profile: @profile, vision: vision)
      head = prompt[0, prompt.index(WARMUP_CUT) || 0]
      cut = head.rindex(user_opener)
      cut&.positive? ? [head[0, cut], images] : nil
    end

    WARMUP_CUT = "chi-warmup-cut"
    private_constant :WARMUP_CUT

    # What the native prompt and the warm-up send of the conversation
    # (LLMContextView.for), under the turn's strategy or the one given (the
    # warm-up's, the next turn's).
    def llm_context_view(llm_context = turn_settings&.llm_context) = LLMContextView.for(llm_context)

    # The Engine started a turn-end warm-up: it prefills the next prompt
    # off the clock, so the next request's cache counts are against it, not
    # the last request (the re-prefill meter starts over, ReprefillMeter#reset!).
    def warmed_up!
      @reprefill.reset!
    end

    # Public wrapper so other loops (e.g. the chat loop) can strip
    # per-profile thought blocks from finished model text without duplicating the
    # Gemma 4 / Qwen 3.6 logic. Mirrors the native loop's "strip before deciding
    # whether the model called a tool / returning the final answer".
    def strip_model_thought(text)
      strip_thought_blocks(text)
    end

    # Per-profile parse strategy. Rebuilt when the active profile changes
    # (the profile may be re-inferred per run when not explicitly pinned).
    # Public so other loops (and specs) can reach the active profile's parser.
    def parser
      @parser = ToolCallParser.for_profile(@profile) if @parser_profile != @profile
      @parser_profile = @profile
      @parser
    end

    private

    # The generation's thinking: what the stream split into the thinking
    # lane, else what the profile's thought blocks hold (an empty thought, a
    # bare Gemma <|think|> cue, a response that wasn't streamed).
    def thinking_chars(response, streamed)
      return streamed if streamed.positive?

      response.length - strip_thought_blocks(response).length
    end

    # Remove thought blocks from model output. The format depends on profile
    # (Gemma 4 <|think|>/channel blocks vs Qwen 3.6 literal think tokens);
    # the per-profile logic lives in ToolCallParser.
    def strip_thought_blocks(text)
      parser.strip_thought(text)
    end

    # What opens a user turn in the profile's format.
    def user_opener
      @profile.uses_role_prefixes? ? @profile.user_prefix : "#{@profile.turn_start}user\n"
    end

    # +keep_thought_from+: model messages from this index on keep their
    # thought blocks (a resumed run's); nil strips every one.
    # A model message is rebuilt from an allow-list: `display`,
    # `display_refs`, a block fix's stamp, its wall time (MessageTime::KEY)
    # and its edits (an edit the model's view applies rides on the entry,
    # LLMContextEdit; the prompt formatter never reads it) ride along so the
    # stored conversation keeps them; the prompt formatter never reads them
    # (AnswerDisplay, AnswerRefs, BlockFix::STAMP, MessageTime).
    def sanitize_history(messages, keep_thought_from: nil)
      messages.each_with_index.map do |m, index|
        if m[:role] == "model" && keep_thought_from && index >= keep_thought_from
          { role: m[:role], content: m[:content].to_s, display: m[:display], display_refs: m[:display_refs],
            BlockFix::STAMP => m[BlockFix::STAMP], MessageTime::KEY => m[MessageTime::KEY],
            edits: m[:edits] }.compact
        elsif m[:role] == "model"
          { role: m[:role], content: strip_thought_blocks(m[:content].to_s), display: m[:display],
            display_refs: m[:display_refs], BlockFix::STAMP => m[BlockFix::STAMP],
            MessageTime::KEY => m[MessageTime::KEY], edits: m[:edits] }.compact
        else
          m.dup
        end
      end
    end

    # Standard multi-turn compliance: never pass prior raw thought blocks,
    # but a resumed run's (+keep_thought_from+, ReasoningHistory.run_start): the same
    # run going on after a step-limit Continue.
    def prepare_conversation(messages, keep_thought_from: nil) = sanitize_history(messages, keep_thought_from: keep_thought_from)

    def duplicate_conversation(messages)
      messages.map(&:dup)
    end

    def last_model_content(conversation)
      message = conversation.reverse.find { |entry| entry[:role] == "model" }
      message ? message[:content].to_s : ""
    end

    def tool_response_turn?(message)
      message && message[:role] == "tool_response"
    end
  end
end
