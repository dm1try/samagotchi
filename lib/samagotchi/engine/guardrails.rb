# frozen_string_literal: true

require_relative "../guardrails/approval"
require_relative "../speaker"

module Samagotchi
  class Engine
    # The tool guardrails (GuardrailWiring, forwarded): who answers an
    # approval, the rules and approvals, their state dir, and the load
    # warnings the first turn announces. Writes @state_dir,
    # @guardrail_failures_announced; reads @guardrail_wiring, @turn_state,
    # @guardrail_failures, @plugin_failures, @hook_routes.
    module GuardrailsPart
      # ── Guardrails ─────────────────────────────────────────────────────────────

      # Who can answer an approval: :worker or :non_interactive (the
      # default, so a bare Engine denies instead of waiting for nobody). Set
      # by the host (TerminalUI, Worker).
      def interface
        @guardrail_wiring.interface
      end

      def interface=(value)
        @guardrail_wiring.interface = value
      end

      def guardrail_state_dir=(state_dir)
        # Also where list_sessions and send_note look for other sessions.
        @state_dir = state_dir
        @guardrail_wiring.state_dir = state_dir
      end

      # The YAML rules, read again when a file changed (GuardrailWiring#rules).
      # @return [Guardrails::Rules]
      def guardrail_rules
        @guardrail_wiring.rules
      end

      # @return [Guardrails::LoadFailures]
      attr_reader :guardrail_failures

      # @return [Guardrails::Approvals]
      def guardrail_approvals
        @guardrail_wiring.approvals
      end

      # @return [Guardrails::LoadFailures] the plugins that failed to load
      attr_reader :plugin_failures

      # Once per Engine, on its first turn: what failed to load, so every UI
      # (the attached TUI, the web, a one-shot's stderr) shows it: the guardrails, then the plugins
      # (label: "plugins"; the UIs say guardrails without one), the memory
      # warnings (label: "memory": #memory_load_warnings), then the notices and cards plugins showed as they loaded.
      def announce_guardrail_failures(on_event)
        return if @guardrail_failures_announced

        @guardrail_failures_announced = true
        message = @guardrail_failures.message
        emit_event(on_event, { type: :guardrail_warning, message: message }) if message
        plugins = @plugin_failures.message
        emit_event(on_event, { type: :guardrail_warning, message: plugins, label: "plugins" }) if plugins
        memory_load_warnings.each { |event| emit_event(on_event, event) }
        @extension_load.held_events.each { |event| emit_event(on_event, event) }
      end
      private :announce_guardrail_failures

      # The warning the first turn announced (nil before it, or with nothing
      # failed), for a UI that joins later (Bridge#snapshot).
      def guardrail_warning
        @guardrail_failures.message if @guardrail_failures_announced
      end

      # The plugins' load warning the first turn announced, likewise, what
      # their failed chi.on handlers told (HookRoutes#plugin_hook_failed),
      # and the start lines of a worker's start (Plugin::Runtime#start_text,
      # no lock: read with the event log held; a bundle that ran another
      # version until its worker left).
      def plugin_warning
        loaded = @plugin_failures.message if @guardrail_failures_announced
        [loaded, @hook_routes.hook_failures_message, @plugin_runtime&.start_text].compact.join("; ").then { |text| text unless text.empty? }
      end

      # Ask the user to approve a call the gate voted `ask` on
      # (GuardrailWiring#request_approval), for the running turn (its
      # author), else the last one. The gate's own asks come with their
      # call's TurnContext instead.
      # @param verdict [Guardrails::Verdict]
      # @return [Guardrails::Verdict]
      def request_approval(verdict)
        @guardrail_wiring.request_approval(verdict, turn_context || last_turn_context)
      end

      # A question of turn +turn_id+ closed (QuestionDesk's closed:). What
      # the owner said on it is newer than the turn's message, so no later
      # call of the turn runs by that message (#more_lines?). This goes for
      # the model's question however it closed, and for an approval card,
      # its own or a relayed one, that closed with anything but an Allow.
      # A hook's or a command's question says nothing of the calls.
      # @param result [QuestionAnswer, Hash, String, nil] QuestionDesk#open_question's
      def question_closed(fields, result, turn_id)
        return unless [nil, Guardrails::Approval::KIND].include?(fields[:kind])
        return if fields[:approval] && Guardrails::Approval.allowed_scope(result, fields[:approval][:scopes])

        @turn_state.owner_answered!(turn_id)
      end
      private :question_closed

      # Whether another line came for the running +turn+ after its prompt:
      # one merged into it, or a person's that waits for the next boundary
      # (it may take the request back), or an answer on a card or a question
      # (#question_closed). True too when the turn's prompt isn't
      # found in its conversation; a probe that raises, raises.
      # @param turn [TurnContext]
      def more_lines?(turn)
        return true if @turn_state.owner_answered?(turn.id)

        messages = live_conversation&.dup
        prompt = messages&.rindex { |message| Speaker.turn_prompt?(message) && message[:turn_id] == turn.id }
        return true if prompt.nil? || messages.drop(prompt + 1).any? { |message| Speaker.input?(message) }

        !!@turn_state.input_waiting&.call(person: true)
      end
      private :more_lines?
    end
  end
end
