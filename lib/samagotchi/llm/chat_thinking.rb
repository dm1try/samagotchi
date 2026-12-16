# frozen_string_literal: true

module Samagotchi
  module LLM
    module ChatThinking
      def sent_thinking = Thinking.sent_level(thinking, @turn_efforts&.efforts)

      def prepare_efforts
        adapter.retry_failed_listing! if adapter.respond_to?(:retry_failed_listing!)
      end

      def settle_efforts(model, window)
        @turn_efforts = if adapter.respond_to?(:settle_efforts)
                          adapter.settle_efforts(model, server: window&.source == :server)
                        end
      end
    end
  end
end
