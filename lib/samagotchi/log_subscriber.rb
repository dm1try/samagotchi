# frozen_string_literal: true

require_relative "log"
require_relative "turn_origin"

module Samagotchi
  # The event trail: a SessionObserver subscriber (next to SessionMetrics)
  # that writes what happened in a session, in order, as `turn` records.
  # Both loops (native and chat) emit the same vocabulary, so every host
  # leaves the same trail. Event names are the observer's types.
  #
  # INFO carries sizes and timings, never the text of a prompt, answer or
  # tool output (DEBUG dumps are the loops' and ToolHost's). It runs under the observer's
  # lock: it only formats and appends (Log never blocks on rotation).
  class LogSubscriber
    TAG = :turn
    # One line each, with a few of their own fields (never text).
    # (:question_requested has its id inside its question: its own method.)
    ANNOUNCED = {
      turn_enqueued: %i[enqueued_id client_id],
      turn_dequeued: %i[enqueued_id client_id],
      command_queued: %i[command_id client_id],
      command_started: %i[command_id client_id],
      command_ran: %i[command_id client_id status],
      prompt_restored: [],
      continue_offered: %i[no_interrupt],
      continue_resolved: [],
      context_added: %i[note_id source],
      reminder_injected: [],
      question_answered: %i[id],
      question_cancelled: %i[id reason kind waited_s],
      question_relay: %i[id reason],
      generation_cancelled: %i[iteration],
      empty_answer_retry: %i[iteration attempt of finish_reason thinking_chars stopped_by malformed]
    }.freeze

    # @param session_id [#call] the session the events are about (the
    #   Engine's current one), as the records' sid
    def initialize(session_id: -> {}, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @session_id = session_id
      @clock = clock
      @turn_started_at = nil
      @generation_started_at = {}
      @tool_started_at = {}
    end

    def call(event)
      type = event[:type]&.to_sym
      return unless type

      handler = :"on_#{type}"
      if respond_to?(handler, true)
        send(handler, event)
      elsif ANNOUNCED.key?(type)
        log(:info, type, **event.slice(*ANNOUNCED[type]), **origin(event), **items(event))
      end
    rescue StandardError
      nil
    end

    private

    def on_turn_started(event)
      @turn_started_at = @clock.call
      @generation_started_at.clear
      @tool_started_at.clear
      # turn_id: the turn's id in the session's analytics; enqueued_id: its turn_enqueued's.
      log(:info, :turn_started, session: event[:session_id], turn_id: event[:turn_id],
                                enqueued_id: TurnOrigin.from(event[:origin])&.enqueued_id, prompt_chars: event[:prompt].to_s.length,
                                continue: event[:continue] || nil, resumed: event[:resumed] || nil, **items(event),
                                **origin(event))
    end

    def on_question_requested(event)
      log(:info, :question_requested, id: event.dig(:pending_question, :id), **origin(event))
    end

    def on_turn_completed(event)
      summary = event[:turn_summary] || {}
      log(:info, :turn_completed, ms: since(@turn_started_at), result_chars: summary[:output].to_s.length,
                                  tools: Array(summary[:tool_activity]).size,
                                  exhausted: summary[:exhausted] || nil, **origin(event))
    end

    # Queued messages that went into the running turn: their turn_enqueued's ids.
    def on_input_merged(event)
      ids = Array(event[:origins]).filter_map { |origin| TurnOrigin.from(origin)&.enqueued_id }
      log(:info, :input_merged, count: event[:count], enqueued_ids: (ids.join(",") if ids.any?))
    end

    # A plugin's steers by count and source, never their text.
    def on_pending_input_merged(event)
      steers = Array(event[:steers])
      log(:info, :pending_input_merged, **event.slice(:iteration, :count),
                                        steers: steers.empty? ? nil : steers.size,
                                        steer_sources: steers.empty? ? nil : steers.map { |s| s[:source] }.uniq.join(","),
                                        **origin(event))
    end

    def on_turn_canceled(event)
      log(:info, :turn_canceled, ms: since(@turn_started_at), reason: event[:cancellation_reason], by: event[:cancelled_by],
                                 **origin(event))
    end

    def on_turn_failed(event)
      log(:warn, :turn_failed, ms: since(@turn_started_at), error: event[:error_class], error_kind: event[:error_kind],
                               host: event[:host], retryable: event[:retryable],
                               msg: (event[:summary] || event[:message]).to_s[0, 300], **origin(event))
    end

    def on_generation_started(event)
      @generation_started_at[event[:iteration]] = @clock.call
      log(:debug, :generation_started, iteration: event[:iteration], profile: event[:profile],
                                       context_window: event[:context_window_tokens])
    end

    def on_generation_completed(event)
      ms = since(@generation_started_at.delete(event[:iteration]))
      log(:info, :generation_completed, iteration: event[:iteration], ms: ms,
                                        served_model: event[:served_model], provider: event[:served_provider],
                                        requested_model: event[:requested_model],
                                        content_length: event[:content_length],
                                        thinking_chars: event[:thinking_chars], finish_reason: event[:finish_reason],
                                        stopped_by: event[:stopped_by], prompt: event[:prompt_tokens],
                                        cached: event[:cached_tokens], cache_write: event[:cache_write_tokens],
                                        reprefill: event[:reprefill_tokens], out: event[:out],
                                        draft_n: event[:draft_n], draft_accepted: event[:draft_accepted])
      return unless event[:stopped_by]

      # A plugin (stop_generation) or a steer (Engine#cut_for_steer, by
      # "steer") cut this generation; the turn goes on.
      log(:info, :generation_stopped, iteration: event[:iteration], by: event[:stopped_by],
                                      reason: event[:stop_reason].to_s[0, 200], thinking_chars: event[:thinking_chars], ms: ms)
    end

    def on_generation_retrying(event)
      log(:warn, :generation_retrying, iteration: event[:iteration], reason: event[:reason], attempt: event[:attempt],
                                       max_retries: event[:max_retries], delay_s: event[:next_delay],
                                       error: event[:error_class], msg: event[:error_message].to_s[0, 300])
    end

    def on_tool_call_started(event)
      @tool_started_at[[event[:iteration], event[:call_index]]] = @clock.call
    end

    def on_tool_call_completed(event)
      # A tool's output can be any bytes (invalid UTF-8 would fail the match).
      output = event[:output].to_s.scrub
      # ms leaves out a guardrail approval wait (waited_ms, logged apart).
      waited = event[:waited_ms].to_i
      ms = since(@tool_started_at.delete([event[:iteration], event[:call_index]]))
      ms = [ms - waited, 0].max if ms
      log(:info, :tool_call_completed, iteration: event[:iteration], tool: event[:tool],
                                       ms: ms, waited_ms: (waited if waited.positive?),
                                       output_chars: output.length, truncated: event[:output_truncated] || nil,
                                       saved: (true if event[:output_file]),
                                       status: failed_status(event, output),
                                       error: tool_error?(output) || nil)
    end

    def on_guardrail_warning(event)
      log(:warn, :guardrail_warning, label: event[:label], msg: event[:message].to_s[0, 300])
    end

    # A hook's notice to the user: who said it and what (its text is the
    # hook's, not the user's or the model's).
    def on_hook_notice(event)
      level = event[:level].to_s == "warn" ? :warn : :info
      log(level, :hook_notice, hook: event[:hook], fallback_for: event[:fallback_for], msg: event[:text].to_s[0, 300])
    end

    # after_turn hooks presented the answer (AnswerDisplay) or attached refs
    # to it (AnswerRefs): the display's size and the refs' count only (none
    # for the display: nil that says nothing was presented).
    def on_answer_display(event)
      return unless event[:display] || event[:refs]

      log(:info, :answer_display, chars: event[:display]&.length, refs: event[:refs])
    end

    # A card shown to the user (Engine#show_card): whose, which, and its
    # title (the body is the plugin's text; not logged).
    def on_card(event)
      log(:info, :card, source: event[:source], id: event[:id], actions: Array(event[:actions]).size,
                        msg: event[:title].to_s[0, 300])
    end

    def on_recap_ready(event)
      log(:info, :recap_ready, chars: event[:recap].to_s.length, generation: event[:generation], covered: event[:covered])
    end

    # How a call that didn't go well ended ("error", "blocked", "stopped"),
    # nil for ok: its activity's status, which SessionMetrics counts and the
    # UIs show. A dispatcher that raised left no activity: its text says so.
    def failed_status(event, output)
      status = event.dig(:activity, :status) || ("error" if tool_error?(output))
      status unless status == "ok"
    end

    # The record's error=, narrower than status=: the call's answer is an
    # "Error:" text. A command that ran and exited non-zero, or a task_wait
    # on a failed task, is status=error without it.
    # "[read] Error: …" (the dispatch failed) or "[read]\nError: …" (the
    # tool said so), and an unknown tool's bare "Error: …".
    def tool_error?(output)
      output.match?(/\A(?:\[[^\]\n]*\]\s*)?Error:/)
    end

    def origin(event)
      client = TurnOrigin.from(event[:origin])&.client_id
      client ? { client_id: client } : {}
    end

    def items(event)
      images = Array(event[:images]).size
      images.positive? ? { images: images } : {}
    end

    def since(started)
      started ? ((@clock.call - started) * 1000).round : nil
    end

    def log(level, event, **fields)
      Log.public_send(level, TAG, event, sid: @session_id.call, **fields)
    end
  end
end
