# frozen_string_literal: true

require_relative "../llm_context_plugin"
require_relative "../llm_context_view"
require_relative "../plugin/conversation_change"

module Samagotchi
  class Engine
    # Where a plugin's ctx.conversation call lands (messages-edit P5,
    # design 5; Plugin::Conversation, LLMContextPlugin): the Host's
    # +conversation+. Reads @session, @turn_state, @kernel; writes the
    # session's messages only through #replace_messages.
    #
    # - A hook on the running turn's own thread, once the loop's turn has
    #   started (its first before_generation on): the turn's own copy
    #   (KernelLoop#llm_context_turn, the one forget_outputs edits), so the
    #   next request sends the edit; its ✂ row, its wipe tally shared with
    #   the agent's forgets.
    # - A command between turns, or a hook after the turn's end event
    #   (after_turn, session_end: #end_turn has kept the turn): the stored
    #   messages, edited on a copy that #replace_messages puts in place (a
    #   hidden entry the saved recap covers discards it). A command's change
    #   is told to its caller (Plugin::ConversationChange.changed!: the worker
    #   saves, the rollback window closes); after_turn's is saved with the
    #   turn.
    # - Refused (fail closed): a thread beside the running turn (an anytime
    #   command, a service: the turn's end would overwrite the stored
    #   messages), a hook before the loop's turn started (before_turn: the
    #   kernel still holds the last turn's copy), any call in a
    #   participant's turn, no session.
    module PluginConversationPart
      # @param handler [Boolean] a hook of the plugin runs on this thread
      # @return [LLMContextPlugin::Place, Symbol] a key of
      #   Plugin::Conversation::WORDS when it can't
      def plugin_conversation_place(handler)
        session = @session or return :no_session

        case @turn_state.phase
        when :beside then :turn_runs
        when :turn then turn_place(handler)
        when :post then turn_context&.participant? ? :participant : stored_place(session, turn_context, post_tally)
        else stored_place(session, nil)
        end
      end

      private

      # The running turn's own copy (a hook's; a command never runs on the
      # turn's thread).
      def turn_place(handler)
        context = turn_context
        return :participant if context&.participant?

        turn = @kernel.llm_context_turn
        return :not_started unless handler && turn && context && turn.turn_id == context.id

        LLMContextPlugin::Place.new(where: :turn, conversation: turn.conversation,
                                    layers: context.settings&.llm_context&.active_layers || [], guard: edit_guard,
                                    turn_context: context, emit: turn.emit, tally: turn.tally, turn_id: context.id,
                                    model: effective_model_ref)
      end

      # After the turn's end (after_turn, session_end): the ended turn's wipe
      # tally, so its hooks' edits count with its forgets (design 6); nil
      # when the kernel's copy is another turn's.
      def post_tally
        turn = @kernel.llm_context_turn
        turn.tally if turn && turn_context && turn.turn_id == turn_context.id
      end

      # The stored messages, under the next turn's strategy. The commit is a
      # compare-and-swap under the event lock: the list the call read must
      # still be the session's, and between turns no turn may have started
      # (an anytime or panel command runs on its own thread, and a card it
      # waits on can outlast a whole turn), else nothing is saved
      # (ConversationError :changed) rather than a stale copy put back.
      def stored_place(session, context, tally = nil)
        read = session.messages
        captured = Array(read)
        commit = lambda do |messages|
          synchronize_events do
            stale = !@session.equal?(session) || !session.messages.equal?(read) ||
                    Array(session.messages).size != captured.size || (context.nil? && @turn_state.running?)
            raise Plugin::ConversationError, Plugin::Conversation::WORDS.fetch(:changed) if stale

            replace_messages(messages)
            announce_working_set(session)
          end
          Plugin::ConversationChange.changed!
        end
        LLMContextPlugin::Place.new(where: :stored, conversation: captured,
                                    layers: LLMContextView.new(strategy: working_set_strategy).layers, guard: edit_guard,
                                    turn_context: context, commit: commit, turn_id: context&.id, model: effective_model_ref,
                                    **{ tally: tally }.compact)
      end
    end
  end
end
