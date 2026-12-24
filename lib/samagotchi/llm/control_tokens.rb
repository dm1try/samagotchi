# frozen_string_literal: true

require "json"

module Samagotchi
  module LLM
    # A model's control tokens (`<|im_start|>`, `<turn|>`, `[INST]`) as plain
    # text a server can't read as tokens, and back. llama.cpp's chat API
    # tokenizes the rendered prompt with its special tokens on, so such a word
    # in a file or a web page speaks as the template does ("the user says…").
    # OpenAIChat sends the stand-ins and restores them in the answer, so
    # nothing outside the adapter sees one (docs/internals/engine.md, "Control
    # tokens in plain text").
    #
    # `<X>` becomes `[[LITERAL:X]]`, `[X]` becomes `[[LITERAL:(X)]]`, and
    # `[[LITERAL:` itself becomes `[[LITERAL:literal]]`, so any text comes back
    # exact: .restore(.escape(text)) == text. The words are told by their
    # shape, whatever the model: one that is no token here costs a few tokens.
    #
    # The same text always gives the same bytes (prompt caching), and every
    # method returns the very object it got when it holds nothing to swap.
    module ControlTokens
      OPEN = "[[LITERAL:"

      # What a barred token may be named. No space, quote, comma or bracket:
      # `a <| b |> c` in code is no token.
      NAME = /[^\s"',<>|｜\[\]]{1,64}/
      # `<|name|>`, `<|name>`, `<name|>` (Gemma 4), `<|"|>` (its quote),
      # `<｜name｜>` (DeepSeek), and the ones without a bar: Qwen's thought,
      # its calls and results (a result stands inside a user turn, so a forged
      # close speaks as the user), Gemma 3's turns.
      ANGLE = %r{\|"\||\|#{NAME}\|?|#{NAME}\||｜#{NAME}｜|/?(?:think|tool_call|tool_response|start_of_turn|end_of_turn)}
      # Mistral's.
      SQUARE = %r{/?(?:INST|SYSTEM_PROMPT|AVAILABLE_TOOLS|TOOL_CALLS|TOOL_RESULTS|ARGS)}

      TOKEN = /<(?<angle>#{ANGLE})>|\[(?<square>#{SQUARE})\]|\[\[LITERAL:/
      STAND_IN = /\[\[LITERAL:(?:(?<angle>#{ANGLE})|\((?<square>#{SQUARE})\)|literal)\]\]/

      # The JSON Schema keys of a tool whose text the model reads: text, and
      # values at any depth. Not `pattern`: a server may build its grammar
      # from it.
      SCHEMA_TEXT = %w[description title].freeze
      SCHEMA_VALUES = %w[enum const default examples].freeze
      # Maps of name => schema: their keys are names, not schema keys.
      SCHEMA_MAPS = %w[properties patternProperties $defs definitions dependentSchemas].freeze

      module_function

      # @param text [String]
      # @return [String] +text+ itself when it holds no token
      def escape(text)
        source = readable(text)
        return text unless source&.match?(TOKEN)

        source.gsub(TOKEN) do
          found = Regexp.last_match
          if found[:angle] then "[[LITERAL:#{found[:angle]}]]"
          elsif found[:square] then "[[LITERAL:(#{found[:square]})]]"
          else "[[LITERAL:literal]]"
          end
        end
      end

      # Every whole stand-in in +text+ as the word it stands for; a half or a
      # changed one stays.
      def restore(text)
        return text unless text.include?(OPEN)

        text.gsub(STAND_IN) do
          found = Regexp.last_match
          if found[:angle] then "<#{found[:angle]}>"
          elsif found[:square] then "[#{found[:square]}]"
          else OPEN
          end
        end
      end

      # .escape and .restore on every String in +value+ (Hash keys too).
      def escape_deep(value) = deep(value) { |text| escape(text) }
      def restore_deep(value) = deep(value) { |text| restore(text) }

      # A request's wire messages and tools with their tokens swapped, or nil
      # when they hold none.
      # @return [Array(Array<Hash>, Array<Hash>), nil]
      def escape_request(messages, tools)
        swapped = [escape_messages(messages), escape_schema(tools)]
        swapped unless swapped[0].equal?(messages) && swapped[1].equal?(tools)
      end

      # The wire messages' text: contents (a parts list's text parts, never an
      # image's data), reasoning sent back, tool calls' arguments.
      def escape_messages(messages)
        each_item(messages) do |message|
          each_value(message) do |key, value|
            case key.to_s
            when "content" then escape_content(value)
            when "reasoning_content" then value.is_a?(String) ? escape(value) : value
            when "tool_calls" then escape_calls(value)
            else value
            end
          end
        end
      end

      # Tool definitions, or any part of one (SCHEMA_TEXT, SCHEMA_VALUES).
      def escape_schema(node, names: false)
        case node
        when Array then each_item(node) { |item| escape_schema(item) }
        when Hash
          each_value(node) do |key, value|
            key = key.to_s
            if names then escape_schema(value)
            elsif SCHEMA_VALUES.include?(key) then escape_deep(value)
            elsif SCHEMA_TEXT.include?(key) && value.is_a?(String) then escape(value)
            else escape_schema(value, names: SCHEMA_MAPS.include?(key))
            end
          end
        else node
        end
      end

      # A call's arguments, a JSON text: its Strings swapped, the text made
      # again only then (the server's template reads the parsed values, and a
      # match on the text could run across two of them, or miss a <).
      # Text that isn't JSON is swapped as it is.
      def escape_arguments(json)
        return escape_deep(json) unless json.is_a?(String)
        return json unless json.match?(/[<\[]|\\u/)

        begin
          parsed = JSON.parse(json)
          swapped = escape_deep(parsed)
          swapped.equal?(parsed) ? json : JSON.generate(swapped)
        rescue JSON::JSONError
          escape(json)
        end
      end

      def escape_content(content)
        return escape(content) if content.is_a?(String)
        return content unless content.is_a?(Array)

        each_item(content) do |part|
          each_value(part) { |key, value| key.to_s == "text" && value.is_a?(String) ? escape(value) : value }
        end
      end
      private_class_method :escape_content

      def escape_calls(calls)
        each_item(calls) do |call|
          each_value(call) do |key, function|
            next function unless key.to_s == "function"

            each_value(function) { |name, value| name.to_s == "arguments" ? escape_arguments(value) : value }
          end
        end
      end
      private_class_method :escape_calls

      # +text+ as UTF-8, which TOKEN reads; nil when it can't be.
      def readable(text)
        text = text.encode(Encoding::UTF_8) unless text.encoding == Encoding::UTF_8 || text.ascii_only?
        text if text.valid_encoding?
      rescue EncodingError
        nil
      end
      private_class_method :readable

      def deep(value, &swap)
        case value
        when String then yield(value)
        when Array then each_item(value) { |item| deep(item, &swap) }
        when Hash
          pairs = value.map { |key, item| [key.is_a?(String) ? yield(key) : key, deep(item, &swap)] }
          same = value.each_with_index.all? { |(key, item), at| key.equal?(pairs[at][0]) && item.equal?(pairs[at][1]) }
          same ? value : pairs.to_h
        else value
        end
      end
      private_class_method :deep

      # +list+ with each item through the block; +list+ itself when none
      # changed (or it is no Array).
      def each_item(list, &)
        return list unless list.is_a?(Array)

        items = list.map(&)
        items.each_with_index.all? { |item, at| item.equal?(list[at]) } ? list : items
      end
      private_class_method :each_item

      # As .each_item, for a Hash's values.
      def each_value(hash)
        return hash unless hash.is_a?(Hash)

        changed = hash.to_h { |key, value| [key, yield(key, value)] }
        changed.all? { |key, value| value.equal?(hash[key]) } ? hash : changed
      end
      private_class_method :each_value

      # .restore over a stream: #add gives back the text that is certain, and
      # holds a tail that may be the start of a stand-in (under 80 characters)
      # until the next piece, or #flush. The pieces joined are .restore of the
      # whole.
      class Restorer
        # A start of a stand-in at the end of the text: some of OPEN, or OPEN
        # and what a name may hold.
        HELD = OPEN.chars.reverse.reduce("[^\\s,<>\\[\\]]{0,67}\\]?") { |rest, char| "#{Regexp.escape(char)}(?:#{rest})?" }
                   .then { |pattern| /#{pattern}\z/ }

        def initialize
          @tail = ""
        end

        # @return [String]
        def add(delta)
          return delta if @tail.empty? && !delta.include?("[")

          text = @tail + delta
          at = text.index(HELD) || text.length
          @tail = text[at..]
          ControlTokens.restore(text[0, at])
        end

        # The held tail, as it is: no stand-in was completed.
        # @return [String]
        def flush
          tail = @tail
          @tail = ""
          tail
        end
      end
    end
  end
end
