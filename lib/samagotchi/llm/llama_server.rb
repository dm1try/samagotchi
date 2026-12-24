# frozen_string_literal: true

require_relative "../log"

module Samagotchi
  module LLM
    # Whether a chat host is a llama.cpp server, which reads control tokens
    # out of plain text (ControlTokens), told by its /props: the gate for what
    # OpenAIChat swaps. Asked only for a request that holds such a word.
    module LlamaServer
      # mode: :escape or :keep. reason: :setting (control_tokens: escape),
      # :llama_cpp, :other_server, :last_answer (no clear answer now, the last
      # one counts), :no_answer (none yet: escape, the safe side; the text
      # comes back exact either way).
      Decision = Data.define(:mode, :reason) do
        def escape? = mode == :escape
      end

      # The process's memory, by [server, model]: the last clear answer (a
      # router's models differ, a side request's adapter lives for one
      # request, and Client forgets its /props at a turn's end), and the last
      # Decision logged.
      @answers = {}
      @logged = {}
      @mutex = Mutex.new

      module_function

      # Whether a /props body (parsed) is llama.cpp's.
      def props?(body)
        body.is_a?(Hash) && (body.key?("chat_template") || body.key?("build_info"))
      end

      # What to do with the control tokens in a request to +server+ for
      # +model+. Logs once per server and model, and again when it changes.
      # @param server [String] the API base
      # @param setting [Symbol] :escape, or :ask to go by the block
      # @yieldreturn [Client::ServerProps, nil] the server's /props
      # @return [Decision]
      def control_tokens(server:, model:, setting: :ask, &props)
        key = [server, model.to_s]
        decision = setting == :escape ? Decision.new(mode: :escape, reason: :setting) : ask(key, props)
        log(key, decision)
        decision
      end

      # Forget every answer (specs: before each example).
      def reset!
        @mutex.synchronize { [@answers, @logged].each(&:clear) }
      end

      def ask(key, props)
        now = clear_answer(props&.call)
        known = @mutex.synchronize { now.nil? ? @answers[key] : @answers[key] = now }
        reason = if now.nil? then known.nil? ? :no_answer : :last_answer
                 else now ? :llama_cpp : :other_server
                 end
        Decision.new(mode: known == false ? :keep : :escape, reason: reason)
      end
      private_class_method :ask

      # true or false when +props+ says which server it is: a 200 does, and a
      # 404 (no such route). nil for no answer, a refusal (401) or a server
      # that is loading (503).
      def clear_answer(props)
        return nil unless props
        return props?(props.body) if props.answered?

        props.code == 404 ? false : nil
      end
      private_class_method :clear_answer

      def log(key, decision)
        return if @mutex.synchronize { @logged[key] == decision || !(@logged[key] = decision) }

        Log.info(:model, "control_tokens", mode: decision.mode, reason: decision.reason, server: key[0], model: key[1])
      end
      private_class_method :log
    end
  end
end
