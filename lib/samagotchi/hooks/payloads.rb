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

      # What each key holds: one kind or a list of them. A kind is a class,
      # a value (nil, true, a word chi sends) or a name in SHAPES. The bundle
      # test kit refuses another value (Testing::Bundle#fire), and chi's own
      # specs check every event they fire (spec/support/hook_payload_values.rb);
      # a running chi never looks. A new word or a new nil at a fire site is
      # added here. The entries of messages: are MESSAGEs.
      VALUES = {
        session_start: { session_id: String },
        before_turn: { session_id: String, prompt: [String, nil], resumed: [true, false], messages: Array },
        before_generation: { iteration: Integer },
        # chi leaves a false restarted: out; it reads the same.
        generation_progress: { iteration: Integer, thinking: String, text: String, thinking_chars: Integer,
                               text_chars: Integer, elapsed_ms: Integer, restarted: [true, false] },
        after_generation: { iteration: Integer, response: String, messages: Array },
        before_tool_call: { iteration: Integer, call: :call, params: [String, nil], blocked: [true, false],
                            block_reason: [String, nil], guardrail: :verdict, context: Hash, targets: Hash },
        question_asked: { kind: %w[question approval], text: String, question: Hash, refs: :callable },
        after_tool_call: { iteration: Integer, tool: String, output: String, status: %w[ok error blocked stopped],
                           call: :call, elapsed_ms: [Integer, nil], result: String, tool_id: String },
        after_turn: { status: %w[completed canceled], messages: Array, answer: [String, nil],
                      present: :callable, refs: :callable },
        session_end: { session_id: String },
        participants_changed: { session_id: [String, nil], participants: :people, joined: :people, left: :people },
        peer_wait_ended: { peer: String, session_id: [String, nil], minutes: Integer }
      }.freeze

      # The keys of a message chi promises to bundles (messages: above,
      # ctx.messages, ctx.sessions.read), and what each holds. The others
      # (at, source, hidden…) stay chi's own. .wrong_values checks the entries
      # of messages: by it; a new role chi stores is added here.
      MESSAGE = { role: %w[user model system tool_response], content: String, kind: String }.freeze
      # Those of MESSAGE only some messages have.
      MESSAGE_SOMETIMES = %i[kind].freeze

      # The kinds a class doesn't say: the words for one, and its check.
      SHAPES = {
        call: ["a Hash with a String name:", ->(value) { value.is_a?(Hash) && value[:name].is_a?(String) }],
        verdict: ["the call's verdict", ->(value) { value.respond_to?(:deny!) && value.respond_to?(:ask!) }],
        callable: ["a callable", ->(value) { value.respond_to?(:call) }],
        people: ["an Array of {id:, name:}",
                 ->(value) { value.is_a?(Array) && value.all? { |one| one.is_a?(Hash) && one[:id].is_a?(String) } }]
      }.freeze
      private_constant :SHAPES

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

      # What is wrong with the values in +fields+, by VALUES: a sentence per
      # key ("after_turn's answer: is String or nil, not 1"), for messages:
      # its first wrong entry's. Only the keys that are there; none for an
      # event chi doesn't fire.
      # @return [Array<String>]
      def wrong_values(event, fields)
        VALUES.fetch(event, {}).filter_map do |key, kinds|
          next unless fields.key?(key)

          wrong = wrong_kind(fields[key], kinds)
          next "#{event}'s #{key}: #{wrong}" if wrong

          wrong = wrong_message(fields[key]) if key == :messages
          "#{event}'s #{wrong}" if wrong
        end
      end

      # @return [String, nil] "is String or nil, not 1"; nil for a value of +kinds+
      def wrong_kind(value, kinds)
        kinds = [kinds] unless kinds.is_a?(Array)
        return if kinds.any? { |kind| kind.is_a?(Symbol) ? SHAPES.fetch(kind).last.call(value) : kind === value } # rubocop:disable Style/CaseEquality -- a class or a value

        words = kinds.map { |kind| kind.is_a?(Symbol) ? SHAPES.fetch(kind).first : kind.inspect }
        "is #{words.join(" or ")}, not #{value.inspect[0, 200]}"
      end
      private_class_method :wrong_kind

      # The first entry of +messages+ that is no MESSAGE, and why:
      # 'messages[1][:role]: is "user" or …, not "assistant"'. chi's other
      # keys aren't looked at, only that every key is a symbol (a saved
      # session's are, once loaded: SessionMessages.restore). A nil kind:
      # reads as none.
      # @return [String, nil]
      def wrong_message(messages)
        always = MESSAGE.keys - MESSAGE_SOMETIMES
        messages.each_with_index do |message, index|
          at = "messages[#{index}]"
          wrong = wrong_kind(message, Hash)
          return "#{at}: #{wrong}" if wrong

          others = message.keys.grep_v(Symbol)
          return "#{at}: has the keys #{others.map(&:inspect).join(", ")}; chi's keys are symbols, such as role: and content:" if others.any?

          missing = always - message.keys
          return "#{at}: has no #{missing.map { |key| "#{key}:" }.join(" and no ")}; chi always sends role: and content:" if missing.any?

          MESSAGE.each do |key, kinds|
            next if MESSAGE_SOMETIMES.include?(key) && message[key].nil?

            wrong = wrong_kind(message[key], kinds)
            return "#{at}[:#{key}]: #{wrong}" if wrong
          end
        end
        nil
      end
      private_class_method :wrong_message
    end
  end
end
