# frozen_string_literal: true

require_relative "../thinking"

module Samagotchi
  module LLM
    module ChatThinking
      def sent_thinking = Thinking.sent_level(thinking, @turn_efforts&.efforts)

      def thinking_fields(model = nil)
        return {} if model && @refusals.refused?(:thinking, [adapter, model, sent_thinking])

        adapter.thinking_fields(sent_thinking)
      end

      def thinking_refused!(model)
        @refusals.remember(:thinking, [adapter, model, sent_thinking])
      end

      def prepare_efforts(model)
        return unless adapter.respond_to?(:retry_failed_listing!)
        return if adapter.respond_to?(:settled_efforts) && adapter.settled_efforts(model)

        adapter.retry_failed_listing!
      end

      def effort_window(model, iteration)
        prepare_efforts(model) if iteration == 1
        window = context_window(model)
        settle_efforts(model, window) if iteration == 1
        window
      end

      def settle_efforts(model, window)
        @turn_efforts = if adapter.respond_to?(:settle_efforts)
                          adapter.settle_efforts(model, server: window&.source == :server)
                        end
      end

      def mapped_thinking_event(model, retry_generation:)
        sent = sent_thinking
        return if sent == thinking

        if client.respond_to?(:cached_server_props) && Thinking.effort_ignored?(thinking, client.cached_server_props(model: model))
          return
        end

        options = request_options(retry_generation: retry_generation, model: model)
        messages = replays_content?
        if messages
          return if sampling[:output_config].is_a?(Hash) && sampling[:output_config].key?(:effort)
          return unless options[:output_config].is_a?(Hash) && options[:output_config][:effort] == sent.to_s
          return unless options[:thinking].is_a?(Hash) && options[:thinking][:type] == "adaptive"
        else
          return if sampling.key?(:reasoning_effort)
          return unless options[:reasoning_effort] == sent.to_s
        end
        host = adapter.respond_to?(:host_name) ? adapter.host_name : nil
        host = model if host.to_s.empty?
        { type: :thinking_mapped, level: thinking, sent: sent, model: model, host: host.to_s,
          why: @turn_efforts&.why || :unknown, messages: messages }
      end

      def emit_mapped_thinking(model, retry_generation:)
        event = mapped_thinking_event(model, retry_generation: retry_generation)
        yield event if event
      end
    end
  end
end
