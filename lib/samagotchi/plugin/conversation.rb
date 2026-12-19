# frozen_string_literal: true

require_relative "../llm_context_plugin"

module Samagotchi
  module Plugin
    # ctx.conversation could not run where it was called: from a thread of
    # the plugin's own, a command beside a running turn, a hook before the
    # turn's first request, a participant's turn. The message says which.
    class ConversationError < StandardError; end

    # What ctx.conversation returns (messages-edit P5, docs/plugins.md):
    # the plugin's way to change what the session's conversation sends to
    # the model, through core (LLMContextPlugin). It reads and edits the
    # conversation the edit lands on, never ctx.messages: in a hook of the
    # running turn the turn's own copy (the next request sends the edit),
    # in a command between turns or an after_turn hook the stored one.
    #
    # - #entries(kind:) the rows it may name (LLMContextPlugin::Row: ref,
    #   kind, turn, tokens, tail_tokens, state, text, tool); a hidden or
    #   masked entry's text is what the model reads, never the original.
    # - #edit(ops, note:, dry_run:) drops and replaces ([{op: :drop, refs:
    #   ["t41", "step:t52", "#31:9c1e"]}, {op: :replace, ref:, text:}]),
    #   one batch with one note; a message that is not the model's or a
    #   tool's asks the user first (a card), and so does a wipe of more than
    #   half. dry_run: the numbers, nothing saved, nothing asked.
    # - #restore(batch) takes back its own edits.
    # Each returns an LLMContextPlugin::Done (batch, stored, restored,
    # refused [{ref:, why:}], freed_tokens, tail_tokens, dry_run?, cost).
    #
    # Only from the plugin's own hooks and commands: a thread of its own (a
    # service, a timer, a thread a handler started) raises
    # ConversationError, as do the places below (fail closed).
    class Conversation
      WORDS = {
        own_thread: "ctx.conversation works from the plugin's hooks and commands, not from a thread of its own",
        turn_runs: "a turn runs: a command edits between turns (an edit beside the turn would be lost at its end)",
        not_started: "the turn's conversation starts with its first request: edit from before_generation, " \
                     "after_tool_call or a later hook",
        participant: "a participant's turn: a plugin changes nothing the model is sent in it",
        no_session: "no session yet",
        # MessagesChanged::WORDS too (a stale copy of the stored list).
        changed: "the conversation changed while this ran: nothing was saved; run it again",
        unsupported: "this chi can't edit the conversation from a plugin"
      }.freeze

      # @param bundle [String] the plugin's (its edits are "plugin:BUNDLE")
      # @param seat [#call, nil] (handler) → an LLMContextPlugin::Place, or
      #   a key of WORDS (the Host's +conversation+)
      # @param handler [#call] → whether the plugin's hook runs on this thread
      # @param command [#call] → whether the plugin's command runs on this thread
      def initialize(bundle:, seat:, handler:, command:)
        @bundle = bundle
        @seat = seat
        @handler = handler
        @command = command
      end

      def inspect = "#<#{self.class.name} bundle=#{@bundle}>"

      # @param kind [Symbol, nil] :tool_result, :step, :answer, :message; nil for all
      # @return [Array<LLMContextPlugin::Row>]
      def entries(kind: nil) = LLMContextPlugin.rows(place!, kind: kind)

      # @return [LLMContextPlugin::Done]
      # @raise [ArgumentError] an op that isn't one
      def edit(ops, note:, dry_run: false)
        LLMContextPlugin.edit(place!, ops, note: note, dry_run: dry_run, actor: actor)
      end

      # @param batch [String, Array<String>] a batch id ("b7k2") or refs of
      #   what its edits cover
      # @return [LLMContextPlugin::Done]
      def restore(batch) = LLMContextPlugin.restore(place!, Array(batch), actor: actor)

      private

      def actor = "#{LLMContextEdit::PLUGIN_PREFIX}#{@bundle}"

      # Where the call lands, or ConversationError.
      def place!
        handler = @handler.call
        refuse(:own_thread) unless handler || @command.call
        refuse(:unsupported) unless @seat

        found = @seat.call(handler)
        found.is_a?(Symbol) ? refuse(found) : found
      end

      def refuse(key) = raise(ConversationError, WORDS.fetch(key))
    end
  end
end
