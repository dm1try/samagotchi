# frozen_string_literal: true

require_relative "llm/anthropic_wire"

module Samagotchi
  # What a request sent, kept small enough to hold until the next one, and
  # where the next one first differs from it: the server's cache is good up
  # to there (ReprefillMeter; docs/internals/prompt-caching.md, "Reading the
  # numbers"). Reads what goes out, changes nothing. No message is kept, only
  # its hash and size; the system prompt is the String the session holds.
  module RequestPrefix
    # at: the first that differs: :model (the other loop's request), :tools,
    # :system, :thinking, :control_tokens (what the adapter does with them
    # changed: LLM::LlamaServer), :history. kept: the bytes of the earlier request
    # before it, nil when that can't be said (:thinking: a template may
    # render it anywhere; :control_tokens). dropped: what the first changed message had and
    # now has not, :old_thinking or :old_images (nil: neither).
    Change = Data.define(:at, :kept, :dropped) do
      def initialize(at:, kept:, dropped: nil) = super
    end

    OTHER_LOOP = Change.new(at: :model, kept: 0)

    # An image counts as this many bytes, not its base64 text.
    IMAGE_BYTES = 4_000

    # The first and largest step #common_bytes compares in.
    PIECE = 4_096

    # A chat request. messages: [hash, bytes, has thinking, has an image] of
    # each one after the system message. control_tokens: :escape or :keep,
    # nil when the request holds none (OpenAIChat#control_tokens_form).
    Chat = Data.define(:tools, :tools_bytes, :system, :thinking, :control_tokens, :messages) do
      def bytes = tools_bytes + system.bytesize + messages.sum { |message| message[1] }

      # @param previous [Chat, Native]
      # @return [Change, nil] nil when this request only adds to +previous+
      def change_from(previous)
        return OTHER_LOOP unless previous.is_a?(Chat)
        return Change.new(at: :tools, kept: 0) unless tools == previous.tools

        unless system == previous.system
          return Change.new(at: :system, kept: tools_bytes + RequestPrefix.common_bytes(previous.system, system))
        end
        return Change.new(at: :thinking, kept: nil) unless thinking == previous.thinking
        return Change.new(at: :control_tokens, kept: nil) if tokens_changed?(previous)

        history_change(previous)
      end

      private

      # The first request to hold a control token changes nothing before it.
      def tokens_changed?(previous) = [control_tokens, previous.control_tokens].compact.uniq.size > 1

      def history_change(previous)
        index = previous.messages.each_index.find { |at| messages[at]&.first != previous.messages[at].first } or return

        kept = tools_bytes + system.bytesize + previous.messages.first(index).sum { |message| message[1] }
        Change.new(at: :history, kept: kept, dropped: dropped(previous.messages[index], messages[index]))
      end

      def dropped(before, now)
        return nil unless now
        return :old_thinking if before[2] && !now[2]

        :old_images if before[3] && !now[3]
      end
    end

    # A native request: the prompt as sent; head: how many bytes its system
    # prompt has.
    Native = Data.define(:prompt, :head) do
      def bytes = prompt.bytesize

      # As Chat#change_from. The tools are in the system prompt here, and
      # thinking in the text, so neither is told apart.
      def change_from(previous)
        return OTHER_LOOP unless previous.is_a?(Native)
        return nil if prompt.start_with?(previous.prompt)

        kept = RequestPrefix.common_bytes(previous.prompt, prompt)
        Change.new(at: kept < [head, previous.head].max ? :system : :history, kept: kept)
      end
    end

    class << self
      # @param messages [Array<Hash>] the wire messages (ChatWire#wire_messages)
      # @param tools [Array<Hash>] the request's definitions; a deferred one
      #   counts only as "there are some" (their list may grow unread)
      # @param thinking [Hash] the request's thinking fields
      # @param control_tokens [Symbol, nil] OpenAIChat#control_tokens_form
      # @return [Chat]
      def chat(messages:, tools:, thinking:, control_tokens: nil)
        system = messages.first&.dig(:role) == "system" ? messages.first[:content].to_s : nil
        deferred, declared = tools.partition { |tool| tool[:defer_loading] }
        rest = (system ? messages.drop(1) : messages).map do |message|
          [message.hash, size(message), thinking?(message), image?(message)].freeze
        end
        Chat.new(tools: [declared, deferred.any?].hash, tools_bytes: size(declared), system: system.to_s, thinking: thinking.hash,
                 control_tokens: control_tokens, messages: rest.freeze)
      end

      # @param prompt [String] the formatted prompt
      # @param head [String] the system prompt it starts with
      # @return [Native]
      def native(prompt:, head:) = Native.new(prompt: prompt, head: head.to_s.bytesize)

      # How many bytes +one+ and +two+ start with in common.
      def common_bytes(one, two)
        limit = [one.bytesize, two.bytesize].min
        at = 0
        step = PIECE
        while step.positive?
          at += step while at + step <= limit && one.byteslice(at, step) == two.byteslice(at, step)
          step /= 2
        end
        at
      end

      private

      # The bytes of every String in +value+.
      def size(value)
        case value
        when String then value.start_with?("data:") ? IMAGE_BYTES : value.bytesize
        when Hash then value.each_value.sum { |inner| size(inner) }
        when Array then value.sum { |inner| size(inner) }
        else 0
        end
      end

      def thinking?(message)
        !message[:reasoning_content].nil? ||
          Array(message[:anthropic_content]).any? { |block| LLM::AnthropicWire.thinking_block?(block) }
      end

      def image?(message) = message[:content].is_a?(Array) && message[:content].any? { |part| part[:type] == "image_url" }
    end
  end
end
