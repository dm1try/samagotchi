# frozen_string_literal: true

module Samagotchi
  module Hooks
    # The hook events chi fires (docs/hooks.md), one builder per event: its
    # keywords are the event's keys. Every fire site builds its event here,
    # so a key is renamed in one place and Ruby refuses a wrong one. A
    # required keyword is a key every fire has; an optional one is there
    # only sometimes, and left out of the hash then.
    #
    # Registry#fire adds the RUNTIME keys. The events stay plain hashes,
    # which hooks may change.
    module Payloads
      # The keys that are no event's own: Registry#fire adds them (author in
      # a participant's turn only).
      RUNTIME = %i[hook notify ask_user stop_turn steer stop_generation author].freeze

      module_function

      def session_start(session_id:)
        { type: :session_start, session_id: session_id }
      end

      def before_turn(session_id:, prompt:, resumed:, messages:)
        { type: :before_turn, session_id: session_id, prompt: prompt, resumed: resumed, messages: messages }
      end

      def before_generation(iteration:)
        { type: :before_generation, iteration: iteration }
      end

      def generation_progress(iteration:, thinking:, text:, thinking_chars:, text_chars:, elapsed_ms:, restarted: nil)
        event = { type: :generation_progress, iteration: iteration, thinking: thinking, text: text,
                  thinking_chars: thinking_chars, text_chars: text_chars, elapsed_ms: elapsed_ms,
                  # A question would hold the HTTP read for minutes.
                  ask_user: ->(**) {} }
        event[:restarted] = restarted if restarted
        event
      end

      def after_generation(iteration:, response:, messages:)
        { type: :after_generation, iteration: iteration, response: response, messages: messages }
      end

      def before_tool_call(iteration:, call:, params:, blocked:, block_reason:, guardrail:, context:, targets:)
        { type: :before_tool_call, iteration: iteration, call: call, params: params, blocked: blocked,
          block_reason: block_reason, guardrail: guardrail, context: context, targets: targets }
      end

      # @param refs [AnswerRefs] the event holds its adder
      def question_asked(kind:, text:, question:, refs:)
        event = { type: :question_asked, kind: kind, text: text, question: question,
                  # A question from here would wait inside the one opening.
                  ask_user: ->(**) {} }
        event[:refs] = refs.adder(event)
        event
      end

      def after_tool_call(iteration:, tool:, output:, status:, call:, elapsed_ms:, result:, tool_id: nil)
        event = { type: :after_tool_call, iteration: iteration, tool: tool, output: output, status: status,
                  call: call, elapsed_ms: elapsed_ms, result: result }
        event[:tool_id] = tool_id if tool_id
        event
      end

      # @param present [AnswerDisplay] the event holds its presenter
      # @param refs [AnswerRefs] the event holds its adder
      def after_turn(status:, messages:, answer:, present:, refs:)
        event = { type: :after_turn, status: status, messages: messages, answer: answer }
        event[:present] = present.presenter(event)
        event[:refs] = refs.adder(event)
        event
      end

      def session_end(session_id:)
        { type: :session_end, session_id: session_id }
      end

      def participants_changed(session_id:, participants:, joined:, left:)
        { type: :participants_changed, session_id: session_id, participants: participants, joined: joined, left: left }
      end

      def peer_wait_ended(peer:, session_id:, minutes:)
        { type: :peer_wait_ended, peer: peer, session_id: session_id, minutes: minutes }
      end

      # The builders above, one per event: what #keys reads.
      BUILDERS = singleton_methods(false).freeze

      # An event's own keys, without type and the RUNTIME ones.
      # @return [Array<Symbol>, nil] nil for an event chi doesn't fire
      def keys(event)
        method(event).parameters.map(&:last) if BUILDERS.include?(event)
      end

      # Those of #keys every fire of the event has.
      # @return [Array<Symbol>, nil]
      def required(event)
        method(event).parameters.filter_map { |kind, name| name if kind == :keyreq } if BUILDERS.include?(event)
      end
    end
  end
end
