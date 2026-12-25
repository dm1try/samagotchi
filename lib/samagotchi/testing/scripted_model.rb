# frozen_string_literal: true

require "json"
require_relative "../host_registry"
require_relative "../llm/openai_chat"

module Samagotchi
  module Testing
    # The model of a LiveSession: the real OpenAI adapter, but #chat answers
    # from the turn's script and #list_models lists nothing, so neither sends
    # a request.
    # @api private
    class ScriptedModel < LLM::OpenAIChat
      HOST = "scripted"
      # The session's model, as a turn names it.
      NAME = "#{HOST}:model".freeze
      # No server listens there: a request that got out anyway would fail at once.
      ADDRESS = { host: "127.0.0.1", port: 0, api: :openai, models: {} }.freeze

      # @param on_ask [#call] (messages, tools), as the loop built them, before the answer
      # @param unscripted [#call] (how many asks this turn, how many answers)
      #   → raises: the script has no answer left
      def initialize(on_ask:, unscripted:)
        super(base_url: "http://#{ADDRESS[:host]}:#{ADDRESS[:port]}/v1", host_name: HOST)
        @on_ask = on_ask
        @unscripted = unscripted
        @calls = 0
        script([])
      end

      # The next turn's answers: Hashes with :text, :thinking, or :tool and :args.
      def script(answers)
        @answers = answers
        @used = 0
      end

      # How many of the turn's answers were used.
      attr_reader :used

      def chat(messages:, model:, tools: [], on_delta: nil, **)
        @on_ask.call(messages, tools)
        answer = @answers[@used] or @unscripted.call(@used + 1, @answers.size)
        @used += 1
        answer = answer.call if answer.respond_to?(:call)
        text = answer[:text].to_s
        thinking = answer[:thinking].to_s
        on_delta&.call(content: text, reasoning: thinking, payload: {})
        LLM::ChatResponse.new(text: text, reasoning: thinking, tool_calls: tool_calls(answer), usage: LLM::Usage.none,
                              finish_reason: answer[:tool] ? "tool_calls" : "stop")
      end

      def list_models(**) = []

      private

      def tool_calls(answer)
        return [] unless answer[:tool]

        # The arguments as the wire brings them: JSON, so string keys.
        [LLM::ToolCall.new(id: "call_#{@calls += 1}", name: answer[:tool].to_s, arguments: JSON.parse(JSON.generate(answer[:args] || {})))]
      end

      # The hosts of a LiveSession: one, whose adapter is the ScriptedModel.
      class Registry < HostRegistry
        def initialize(model)
          @model = model
          super(hosts_config: { HOST => ADDRESS })
        end

        def adapter_for(_entry) = @model
      end

      # In place of the host's Client, which a turn asks about the server (its
      # window, the model it serves) whatever the adapter: it asks no one.
      class Server
        def server_props(**) = nil
        def cached_server_props(**) = nil
        def context_window(**) = nil
        def invalidate_context_window! = nil
        def slot_status(*, **) = nil
        def list_models = []
        def list_models_probe = []
      end
    end
  end
end
