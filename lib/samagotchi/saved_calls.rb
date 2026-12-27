# frozen_string_literal: true

require "json"
require_relative "guardrails/verdict"
require_relative "llm_context_side"
require_relative "session_stats"
require_relative "tool_activity"
require_relative "tool_names"
require_relative "tool_response"

module Samagotchi
  # The tool calls of a saved conversation, each with its own result, as
  # stored (SessionMessages.restore's messages): what SavedTurns and
  # GuardBlocks both read. Raw: nothing here is redacted or left out, so a
  # page never gets one of these.
  module SavedCalls
    # A deny's saved text, after its "[tool]" lead (Verdict#deny_text): who
    # denied it, and the rest.
    DENIED = /\AError: #{Regexp.escape(Guardrails::Verdict::DENIED)} \((.*?)\): (.*)\z/m

    # What a call's fields (name, args, result) say.
    module Facts
      def denied? = DENIED.match?(result.to_s)
      def ran? = !result.nil? && !denied?

      # What makes two calls the same: execute's description is only a label.
      def key
        kept = args.is_a?(Hash) && name == ToolNames::Execute::NAME ? args.except("description") : args
        [name, SavedCalls.squeezed(kept)]
      end
    end

    # One saved call: +step+ its message's place in the conversation, +args+
    # parsed (the text itself when it is no JSON), +result+ its own text
    # without the "[tool]" lead (nil: none, or not matched).
    Call = Data.define(:step, :id, :name, :args, :result) do
      include Facts
    end

    module_function

    # The calls made in the message at +step+, in order ([] for none). The
    # results saved together that can't be matched to them are yielded.
    # @yieldparam result [String]
    # @return [Array<Call>]
    def at(messages, step, &)
      said = SessionStats.hashes(messages[step][:tool_calls])
      return [] if said.empty?

      said.zip(results(said, replies_to(messages, step).map { |at| messages[at] }, &)).map do |call, result|
        Call.new(step: step, id: call[:id], name: name_of(call), args: args_of(call), result: result)
      end
    end

    # The places of the results that follow the message at +step+.
    def replies_to(messages, step)
      ((step + 1)...messages.size).take_while { |at| messages[at][:role] == "tool_response" }
    end

    # The guard a deny names: the last part of "rule X, SOURCE" or "hook X,
    # bundle Y" (a rule's id may hold a comma).
    def guard_of(decider)
      case name = decider.split(",").last.to_s.strip
      when "config" then "your rules"
      when "core" then "chi"
      when "", /\Arule / then "hook"
      else name.delete_prefix("bundle ")
      end
    end

    # +value+ with its texts' whitespace collapsed and its keys sorted.
    def squeezed(value)
      case value
      when String then value.gsub(/\s+/, " ").strip
      when Hash then value.to_h { |key, item| [key.to_s, squeezed(item)] }.sort.to_h
      when Array then value.map { |item| squeezed(item) }
      else value
      end
    end

    def function_of(call) = call[:function].is_a?(Hash) ? call[:function] : {}
    def name_of(call) = (call[:name] || function_of(call)["name"]).to_s

    def args_of(call)
      args = call[:arguments] || function_of(call)["arguments"] || call[:args]
      args.is_a?(String) ? JSON.parse(args) : args
    rescue JSON::ParserError
      args
    end

    # The results of the calls +said+ among +replies+, in the calls' order: by
    # id, else a joined entry's parts, when there are as many.
    def results(said, replies, &)
      if replies.any? { |reply| reply[:tool_call_id] }
        return said.map { |call| text_of(replies.find { |reply| !call[:id].nil? && reply[:tool_call_id] == call[:id] }) }
      end

      text = replies.map { |reply| LLMContextView.user_text(reply) }.join(ToolResponse::SEPARATOR)
      parts = (said.size == 1 ? [text] : parts_of(text)).map { |part| ToolActivity.saved_result_text(part) }
      return parts if replies.any? && parts.size == said.size

      parts.each(&) if replies.any? && block_given?
      said.map { nil }
    end

    def text_of(reply) = reply && ToolActivity.saved_result_text(LLMContextView.user_text(reply))

    # A joined entry's results. ToolResponse.split would leave one that
    # opens with a "ran as:" line inside the result before it.
    def parts_of(text)
      text.split(ToolResponse::SEPARATOR, -1).each_with_object([]) do |part, parts|
        next parts << part if parts.empty? || ToolActivity::SAVED_LEAD.match?(part)

        parts[-1] = "#{parts.last}#{ToolResponse::SEPARATOR}#{part}"
      end
    end

    private_class_method :function_of, :name_of, :args_of, :results, :text_of, :parts_of
  end
end
