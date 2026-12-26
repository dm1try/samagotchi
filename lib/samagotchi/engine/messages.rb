# frozen_string_literal: true

require_relative "../answer_tail"
require_relative "../context_note"
require_relative "../llm_context_view"
require_relative "../messages_read"
require_relative "../objectives"

module Samagotchi
  class Engine
    # The session messages API: out-of-turn edits to the current session's
    # conversation (replace, append, a context note, rollback), its
    # checkpoints and last answer, and the running turn's live conversation.
    # Reads @session and @tool_host; every edit goes through
    # #replace_session_messages.
    module MessagesPart
      # The strategy the working set is built under now, as LLMContextView
      # takes it: the running turn's, else the next turn's (#emit_working_set).
      # /working-set's ops act under it.
      # @return [Symbol, Array<Symbol>]
      def working_set_strategy
        working_set_llm_context&.strategy || LLMContextView::NONE
      end

      # What a between-turn change reads before it copies the session's
      # messages (#replace_messages' +expected+).
      # @return [MessagesRead]
      def messages_read(session = @session) = MessagesRead.of(session)

      # Replace the current session's conversation, between turns (a
      # /working-set op's or /edits' copy: #clone_messages, then its edits;
      # a plugin's stored edit). Always a compare-and-swap under the event
      # lock: the session must still hold the list +expected+ read, at its
      # size, and no turn may run but the caller's own after its end (an
      # after_turn hook, TurnState#phase :post), else MessagesChanged and
      # nothing changes (R2-F4).
      # @param messages [Array<Hash>]
      # @param expected [MessagesRead] #messages_read, taken before the copy
      # @return [Array<Hash>] the session's messages
      # @raise [MessagesChanged]
      def replace_messages(messages, expected:)
        raise ArgumentError, "no current session" unless @session

        replaced = synchronize_events do
          stale = !expected.current?(@session) || (@turn_state.running? && @turn_state.phase != :post)
          raise MessagesChanged if stale

          replace_session_messages(@session, messages)
        end
        # A recap a hidden entry made due is asked for outside the lock (a
        # caller that holds it, the plugin's commit, leaves it due).
        replaced.tap { recap_after_hide }
      end

      # Add a context note to the session's conversation, between turns (or
      # as one starts, before it takes its messages: #note_memory_lists): a
      # tail system message the next turn sees, announced as :context_added.
      # The array is replaced, not mutated, and the append and the event
      # happen under the event lock, so a joining UI sees both or neither.
      # The caller saves the session.
      # @param note [Hash] SessionInbox.read_note's shape
      # @param before_turn [String, nil] a turn's id: a turn whose opening is
      #   in the conversation already (a wake's note), and not sent yet, gets
      #   the note before that opening; any other at the end
      # @return [Hash, nil] the message, or nil when the conversation already
      #   holds this note (a note file re-read after a crash)
      def add_context_note(session, note, before_turn: nil)
        synchronize_events do
          next nil if Array(session.messages).any? { |m| m[:note_id] == note[:note_id] }

          message = ContextNote.message(**note)
          entry = note[:objectives] && Objectives.entry(note[:objectives], before: Objectives.build(session.messages))
          messages = Array(session.messages)
          opening = before_turn && messages.index { |m| m[:turn_start] && m[:turn_id] == before_turn }
          replace_session_messages(session, messages.dup.insert(opening || messages.size, message))
          announce({ type: :context_added, session_id: session.id, note_id: note[:note_id], source: note[:source],
                     label: ContextNote.label_of(message), from_session: note[:from_session],
                     from_cwd: note[:from_cwd], text: note[:text], context_source: note[:context_source],
                     created_at: note[:created_at], objectives: entry, peer: note[:peer],
                     **wake_marks(message) }.compact)
          announce_objectives(session) if entry
          @objectives_stage.note(session, note, recorder: system_one_recorder, state_dir: session_state_dir)
          message
        end
      end

      # ── Session messages API ───────────────────────────────────────────────
      #
      # Out-of-turn edits to the current session's conversation (`!cmd` output,
      # rollback after Ctrl-C). Each replaces the array rather than mutating it,
      # so the recap's lock-free snapshot never sees a half-applied edit.

      # The answer a UI shows last (AnswerTail), a copy of that one message
      # only: walked back from the end, never a #messages_checkpoint of the
      # whole conversation (the Bridge's GET tail). +turn_id+: that turn's
      # answer (AnswerTail.find); unknown or nil: the newest.
      # @return [Hash, nil]
      def last_answer_message(turn_id: nil)
        AnswerTail.find(@session&.messages, turn_id: turn_id)&.dup
      end

      # @return [Array<Hash>] a copy of the current session's messages to hand
      #   back to #rollback_to later
      def messages_checkpoint
        clone_messages(@session&.messages)
      end

      # The running turn's conversation as its loop builds it (both loops
      # register it on the tool host's llm_context_turn): the same array the loop
      # appends to, not a copy, so read it on the turn's thread (the pending
      # input drain, at an iteration boundary: TurnCheckpoint), or from another
      # only as a dup, read only (/objectives). nil when no turn runs, and
      # while the running turn's loop has yet to register its own
      # (llm_context_turn is never cleared, and still holds the last turn's
      # then: its turn_id tells them apart).
      # @return [Array<Hash>, nil]
      def live_conversation
        running = turn_context
        return nil unless running

        forget = @tool_host.llm_context_turn
        forget&.turn_id == running.id ? forget.conversation : nil
      end

      # Append messages to the current session's conversation.
      # @param messages [Array<Hash>]
      # @return [Array<Hash>] the session's messages
      def append_messages(messages)
        raise ArgumentError, "no current session" unless @session

        replace_session_messages(@session, Array(@session.messages) + clone_messages(messages))
      end

      # Restore the current session's conversation to a #messages_checkpoint.
      # Between turns the working set is announced when that changed it (a
      # !rollback or a canceled continue dropping the turn's tool calls, the
      # set emptied too), so the page doesn't keep the dropped items until
      # the next request.
      # @param checkpoint [Array<Hash>]
      # @return [Array<Hash>] the session's messages
      def rollback_to(checkpoint)
        raise ArgumentError, "no current session" unless @session

        messages = replace_session_messages(@session, clone_messages(checkpoint))
        unless turn_running?
          announce_working_set
          announce_objectives
        end
        messages
      end

      # Clone a messages array (shallow dup of each element).
      # @param messages [Array<Hash>]
      # @return [Array<Hash>]
      def clone_messages(messages)
        Array(messages).map(&:dup)
      end

      # The list of edits (LLMContextBatch.list) of the conversation as the
      # model has it now (#working_set_view: the running turn's view
      # mid-turn, so its waiting forgets are listed); the Bridge's GET
      # edits. nil with no session.
      # @return [LLMContextBatch::List::Result, nil]
      def edits_list
        view = @session && working_set_view
        return nil unless view

        require_relative "../llm_context_batch"
        LLMContextBatch.list(view.conversation, strategy: view.strategy, cwd: view.cwd)
      end

      # The edits route's dry run of +request+ (EditsCommand.apply on a copy
      # of the session's messages, as the change finds them between turns,
      # under the next turn's strategy): the Bridge's answer. nil with no
      # session.
      # @param request [LLMContextBatch::Request] dry_run
      # @return [Hash, nil]
      def edits_dry_run(request)
        session = @session
        return nil unless session

        require_relative "../edits_command"
        done = EditsCommand.apply(clone_messages(session.messages), request, strategy: working_set_strategy)
        EditsCommand.dry_answer(done, price: cache_restart_price)
      end

      private

      # A wake note's opening marks for its :context_added (a web page draws
      # it as the turn's opening live, as a reload does); a plain note's none.
      def wake_marks(message)
        return {} unless message[:turn_start]

        { turn_start: true, turn_id: message[:turn_id] }
      end

      # The one named seam for replacing a session's conversation (the
      # array is replaced, never mutated in place). No lock: a reader gets
      # the old array or the new one, and both are whole. A drop or replace
      # that lands on what the recap covers discards it
      # (RecapPart#discard_recap_of_hidden). Its callers read the list they
      # replace in the same step, most under the event lock (a turn's end,
      # the answer's display, a note, a block fix); a change made on a copy
      # between turns goes through #replace_messages' compare instead.
      def replace_session_messages(session, messages)
        discard_recap_of_hidden(session.messages, messages) if session.equal?(@session)
        session.messages = messages
      end
    end
  end
end
