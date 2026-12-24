# frozen_string_literal: true

require "json"
require_relative "anthropic_wire"
require_relative "../llm_context_view"
require_relative "../request_prefix"
require_relative "../steer"
require_relative "../tool_loads"
require_relative "../vision_context"

module Samagotchi
  module LLM
    # ChatLoop's wire messages: an engine-format conversation in, the
    # request's messages out. No HTTP and no run state. What it needs of
    # the loop that includes it: @adapter (what its wire takes) and
    # @stable_length (the system prompt's shared part), #settings (the
    # turn's), #vision, #llm_context_view, #reasoning_history,
    # #replays_content?, #tool_changes?, #thinking_fields and
    # #strip_model_thought.
    module ChatWire
      # engine-format conversation -> OpenAI wire messages. Model turns are
      # thought-stripped and carry their tool_calls; tool responses go as tool
      # messages with their tool_call_id; user content goes as parts (a String
      # is wrapped in a text part).
      #
      # The API rejects an assistant tool call without its tool message (and
      # the reverse), so calls and results that don't pair up are sent as
      # text instead: one broken turn must not fail every later request. A
      # tool result without an id (native or older chat history) goes as a
      # user message "[tool results]\n…", valid on every server.
      #
      # Images (+images:+ refs) go as image_url parts after the text. A tool
      # message takes text only, so a run of tool results' images follows it
      # as one user message "[images from tool results]". Images the request
      # leaves out (ImagePlan) become placeholder lines in the text.
      #
      # A model turn carries its saved reasoning as reasoning_content when
      # +reasoning+ (a ReasoningHistory level; the turn's by default) says
      # so: under turn the running turn's only (#reasoning_boundary, with
      # +since+ where the Run's reasoning starts; a steer it merged doesn't
      # move that), under all every one.
      #
      # The conversation goes through the LLMContextView first,
      # as the native prompt does (it keeps every entry in place).
      #
      # On the Messages wire (#replays_content?), a find result's
      # tool message carries its loaded: names (AnthropicWire renders the
      # load); no other wire sees them. A plugin's tool change
      # (ToolLoads) goes only to an adapter that takes tool changes.
      def wire_messages(conversation, since: nil, reasoning: reasoning_history)
        conversation = llm_context_view.messages(conversation)
        # Worked out on every entry, a left-out step's too (the view keeps
        # them in place, marked): the pairs, the reasoning boundary (+since+
        # counts the whole list) and the image plan.
        paired = paired_call_ids(conversation)
        boundary = reasoning_boundary(conversation, since: since, level: reasoning)
        # The last reply with tool calls keeps its thinking blocks past the
        # boundary: a run stopped between steps (Stop, the step limit) left
        # its tool_use last, and Messages wants the thinking before it. Of
        # the entries sent: a left-out last step leaves the one before it.
        last_calls = conversation.rindex { |entry| entry[:role].to_s == "model" && !LLMContextView.left_out?(entry) }
        last_calls = nil unless last_calls && !Array(conversation[last_calls][:tool_calls]).empty?
        plan = ImagePlan.new(conversation, vision)
        tool_images = []
        wire = []
        conversation.each_with_index do |entry, index|
          # A left-out step's entries are skipped here, after the above.
          next if LLMContextView.left_out?(entry)

          items = plan.items(entry, index)
          case entry[:role].to_s
          when "system"
            if ToolLoads.entry?(entry)
              # Only to a host that takes tool changes; never an empty
              # system message elsewhere.
              wire << { role: "system", content: entry[:content].to_s, ToolLoads::KEY => entry[ToolLoads::KEY] } if tool_change_wire?
            else
              wire << system_message(entry, index)
            end
          when "user"
            # A steer or merged input (always a String) goes with its header,
            # an opener with its header or its reply line (Steer.wire_text).
            content = Steer.header(entry) || Steer.reply_line(entry) ? Steer.wire_text(entry, entry[:content].to_s) : entry[:content]
            wire << { role: "user", content: parts(content, items) }
          when "model"
            message = assistant_message(entry, paired)
            message[:reasoning_content] = entry[:thinking] if boundary && index >= boundary && thought?(entry)
            blocks = replay_blocks(entry, paired, keep_thinking: (boundary && index >= boundary) || index == last_calls)
            message[:anthropic_content] = blocks if blocks
            wire << message
          when "tool_response"
            id = entry[:tool_call_id]
            if id && paired.include?(id)
              message = { role: "tool", content: with_placeholders(entry[:content].to_s, items), tool_call_id: id }
              # A find result's loads, only on the Messages wire (AnthropicWire
              # renders the names the request defers); OpenAIChat would send the
              # key as it is.
              message[:loaded] = entry[:loaded] if entry[:loaded].is_a?(Array) && replays_content?
              wire << message
              tool_images.concat(image_parts(items))
            else
              text = "[tool results]\n#{entry[:content]}"
              wire << { role: "user", content: items.empty? ? text : parts(text, items) }
            end
          else
            wire << { role: entry[:role].to_s, content: parts(entry[:content]) }
          end
          next if tool_images.empty? || next_sent(conversation, index)&.dig(:role).to_s == "tool_response"

          wire << { role: "user", content: [{ type: "text", text: TOOL_IMAGES_TEXT }, *tool_images] }
          tool_images = []
        end
        wire
      end

      # The entry after +index+ the request holds (a left-out one skipped).
      def next_sent(conversation, index)
        conversation[(index + 1)..].find { |entry| !LLMContextView.left_out?(entry) }
      end

      # The head system prompt says where its stable part ends
      # (`cache_split:`, a character offset): the adapter puts a remote
      # Claude model's cache breakpoint there (PromptCache) and drops it
      # for every other request.
      def system_message(entry, index)
        text = Steer.wire_text(entry, entry[:content].to_s)
        split = index.zero? && @stable_length&.call(text)
        split ? { role: "system", content: text, cache_split: split } : { role: "system", content: text }
      end

      TOOL_IMAGES_TEXT = "[images from tool results]"

      # Whether this turn's requests carry tool changes (the turn's model).
      def tool_change_wire? = tool_changes?(settings&.model_name)

      # The first index whose model entries carry their reasoning (nil:
      # none do) under +level+. Under turn: +since+ when given, where a
      # Run's reasoning starts (ReasoningHistory.run_start, the native
      # loop's rule: an entry the run merged -- a person's line, a plugin's
      # steer, a Continue's text -- keeps the reasoning before it, so the
      # request after it extends the one before; a continue turn -- a
      # reminder, a context wake, a delegate report's wake -- starts a Run
      # of its own and sends none of the run before it). Without +since+,
      # past the last query (a user message or an entry that starts a turn,
      # turn_start).
      # @return [Integer, nil]
      def reasoning_boundary(conversation, since: nil, level: reasoning_history)
        case level
        when :all then 0
        when :turn
          return since if since

          query = conversation.rindex { |entry| entry[:role].to_s == "user" || entry[:turn_start] == true }
          query ? query + 1 : 0
        end
      end

      # The reasoning +conversation+'s wire messages carry from +since+ on
      # (#reasoning_boundary), in characters.
      # A left-out entry (the view's mark) sends none.
      def reasoning_chars(conversation, since: nil, reasoning: reasoning_history)
        boundary = reasoning_boundary(conversation, since: since, level: reasoning) or return 0
        conversation.drop(boundary).sum do |entry|
          entry[:role].to_s == "model" && thought?(entry) && !LLMContextView.left_out?(entry) ? entry[:thinking].length : 0
        end
      end

      # What a request about to go out sends, for the ReprefillMeter:
      # +messages+ (#wire_messages) and +tools+ (its definitions).
      # @return [RequestPrefix::Chat]
      def request_prefix(messages, tools, model)
        RequestPrefix.chat(messages: messages, tools: tools, thinking: thinking_fields(model),
                           control_tokens: @adapter.control_tokens_form(messages: messages, tools: tools, model: model))
      end

      private

      # Ids of the calls whose assistant turn is followed by a tool message
      # for every one of them (before the next non-tool message).
      def paired_call_ids(conversation)
        paired = []
        conversation.each_with_index do |entry, index|
          ids = Array(entry[:tool_calls]).map { |call| call[:id] }.compact
          next if entry[:role].to_s != "model" || ids.empty?

          answered = conversation[(index + 1)..].take_while { |next_entry| next_entry[:role].to_s == "tool_response" }
                                                .map { |next_entry| next_entry[:tool_call_id] }
          paired.concat(ids) if (ids - answered).empty?
        end
        paired
      end

      def assistant_message(entry, paired)
        text = strip_model_thought(entry[:content].to_s)
        calls = Array(entry[:tool_calls])
        return { role: "assistant", content: text } if calls.empty?

        if calls.all? { |call| paired.include?(call[:id]) }
          { role: "assistant", content: text.empty? ? nil : text,
            tool_calls: calls.map { |call| wire_call(call) } }
        else
          flat = calls.map { |call| "[tool call] #{call[:name]} #{wire_arguments(call[:arguments])}" }
          { role: "assistant", content: [text, *flat].reject(&:empty?).join("\n") }
        end
      end

      def wire_call(call)
        { id: call[:id], type: "function", function: { name: call[:name].to_s, arguments: wire_arguments(call[:arguments]) } }
      end

      # The API wants arguments as a JSON string; a raw (invalid) one stays.
      def wire_arguments(arguments)
        arguments.is_a?(String) ? arguments : JSON.generate(arguments || {})
      end

      # User content as parts: the text first (scrubbed of invalid UTF-8,
      # with a line per image left out), then the images.
      def parts(content, items = [])
        if content.is_a?(Array)
          notes = with_placeholders("", items)
          return content + (notes.empty? ? [] : [{ type: "text", text: notes }]) + image_parts(items)
        end

        [{ type: "text", text: scrub(with_placeholders(content.to_s, items)) }] + image_parts(items)
      end

      def image_parts(items)
        items.select(&:sent?).map { |item| { type: "image_url", image_url: { url: item.data } } }
      end

      def with_placeholders(text, items)
        notes = items.reject(&:sent?).map(&:placeholder)
        notes.empty? ? text : [text, *notes].reject(&:empty?).join("\n")
      end

      def thought?(entry) = entry[:thinking].is_a?(String) && !entry[:thinking].strip.empty?

      # A model entry's saved blocks (anthropic_content) to send back
      # verbatim, for an adapter that replays them: nil when there are none,
      # for an interrupted entry (its partial blocks have no signature), and
      # for one with unpaired calls (it goes as flattened text: a tool_use
      # without its tool_result would fail every later request). Before the
      # reasoning boundary (+keep_thinking+ false) the thinking blocks are
      # left out, which removes them only from the front of the history.
      def replay_blocks(entry, paired, keep_thinking:)
        blocks = entry[:anthropic_content]
        return nil unless replays_content? && blocks.is_a?(Array) && !blocks.empty? && !entry[:interrupted]
        return nil unless Array(entry[:tool_calls]).all? { |call| paired.include?(call[:id]) }

        blocks = blocks.reject { |block| AnthropicWire.thinking_block?(block) } unless keep_thinking
        blocks.empty? ? nil : blocks
      end

      def scrub(text)
        text.encoding == Encoding::UTF_8 && !text.valid_encoding? ? text.scrub("?") : text
      end
    end
  end
end
