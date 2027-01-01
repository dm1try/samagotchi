# frozen_string_literal: true

require "json"
require_relative "../muted_memories"
require_relative "../tools/ask_user_question"
require_relative "../tools/memory"
require_relative "../tools/tool_surface"

module Samagotchi
  class ToolHost
    # What a tool handler (call, kctx) gets: the host's reminder store
    # and peers, the call's turn (+context+, a TurnContext: the participant's
    # mode, the model key), and the memory read and ask-user flows that need
    # them. One per dispatched call.
    class ToolContext
      def initialize(host, context)
        @host = host
        @context = context
      end

      def reminder_store = @host.reminder_store
      def peers = @host.services.peers

      # The participant turn's mode (TurnContext#participant_mode: :pair,
      # :review), nil for the owner's turns.
      def participant_mode = @context.participant_mode
      # The memory overlay key (TurnContext#model_key, frozen at the turn's
      # generate).
      def model_key = @context.model_key
      def fallback_model_key = @context.fallback_model_key
      def muted_memory_names = @host.services.muted_memory_names || []
      # The call's turn (TurnContext): the agent's plugin switch asks its
      # card on it (Plugin::AgentSwitch).
      def turn = @context
      # Plugin::AgentSwitch (Services#plugin_switch), nil without plugins.
      def plugin_switch = @host.services.plugin_switch

      # memory_read with the session's mutes applied: a blank name or a lone
      # index loses the muted memories' lines; a muted name in a comma list is
      # refused with its own error line and the rest is read as usual.
      def muted_memory_read(call)
        muted = @host.services.muted_memory_names || []
        content = call[:content].to_s
        read = lambda do |names|
          Tools::MemoryRead.call(names, scope: call[:scope], model_key: model_key, fallback_model_key: @context.fallback_model_key)
        end
        return read.call(content) if muted.empty?

        named_index = MutedMemories.index_name?(content) && !MutedMemories.muted?(content, muted)
        return MutedMemories.filter_index(read.call(content), muted) if content.strip.empty? || named_index

        names = Tools::MemoryRead.parse_names(content)
        refused, allowed = names.partition { |name| MutedMemories.muted?(name, muted) }
        return read.call(content) if refused.empty?

        errors = refused.map { |name| "Error: memory '#{name}' #{MutedMemories.why(name, muted)}" }
        return errors.join("\n") if allowed.empty?

        found = read.call(allowed.join(","))
        text = [found, *errors].join(Tools::MemoryRead::SEPARATOR)
        found.respond_to?(:reads) ? Tools::MemoryRead::Result.new(text, found.reads) : text
      end

      # ask_user_question: validate the call, then hand the payload to the
      # Engine's question flow (the host's Services#question_handler, which blocks
      # until the user answers). Without one (headless), the payload as JSON
      # so the model sees the options and can ask in plain text.
      def ask_user_question(call)
        payload = Tools::AskUserQuestion.validate(call)
        return payload if payload.is_a?(String)

        handler = @host.services.question_handler
        return JSON.pretty_generate(payload) unless handler

        handler.call(payload).to_s
      rescue StandardError => e
        "Error: ask_user_question handler failed: #{e.message}"
      end

      # forget_outputs: the forget layer's call on the running turn's
      # conversation (ToolHost#forget_outputs).
      def forget_outputs(call) = @host.forget_outputs(call, @context)

      # The turn's Tools::ToolSurface (TurnContext#surface; a bare host's
      # own context has one too, ToolHost#own_context): what the tool
      # index's handlers (find_tools, call_tool) read.
      def surface = Tools::ToolSurface.of(@context)
    end
  end
end
