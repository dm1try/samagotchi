# frozen_string_literal: true

require "samagotchi/llm/openai_chat"
require "samagotchi/thinking"

# Stands in for LLM::OpenAIChat in chat-loop specs: answers #chat with queued
# steps (a ChatResponse, an exception to raise, or a proc called with
# cancel_controller:, on_delta:, on_retry: that returns either), streaming each
# response's reasoning and text as one delta. The last step repeats. Records
# every request.
class FakeChatAdapter
  attr_reader :requests

  def self.text(text, reasoning: "", usage: Samagotchi::LLM::Usage.none)
    Samagotchi::LLM::ChatResponse.new(text: text, reasoning: reasoning, tool_calls: [], usage: usage, finish_reason: "stop")
  end

  # calls: [[id, name, arguments], ...]
  def self.tools(*calls, text: "")
    tool_calls = calls.map { |id, name, arguments| Samagotchi::LLM::ToolCall.new(id: id, name: name, arguments: arguments) }
    Samagotchi::LLM::ChatResponse.new(text: text, reasoning: "", tool_calls: tool_calls, usage: Samagotchi::LLM::Usage.none,
                                      finish_reason: "tool_calls")
  end

  def initialize(*steps)
    @steps = steps
    @requests = []
  end

  def base_url = "http://fake.test/v1"

  # A local server: the window comes from the kernel's client, as for a
  # llama.cpp chat host (OpenAIChat#remote?).
  def remote? = false

  # Its one delta per step carries no tool call (OpenAIChat#tool_call_delta?).
  def tool_call_delta?(_payload) = false

  # No name, so a failure is blamed on the model.
  def host_name = nil

  # The OpenAI wire's answers (OpenAIChat); a spec that wants the Messages
  # wire's overrides them.
  def replays_content? = false
  def loads_tools?(_model) = false
  def tool_changes?(_model) = false
  def control_tokens_form(messages:, tools:, model:) = nil

  # Nothing is known of the efforts it offers (ModelListing#settle_efforts).
  def settle_efforts(_model, server:) = nil

  # The OpenAI wire's thinking fields, as OpenAIChat#thinking_fields.
  def thinking_fields(level) = Samagotchi::Thinking.chat_fields(level)

  def chat(messages:, model:, tools: [], cancel_controller: nil, on_delta: nil, on_retry: nil, options: {},
           session_id: nil)
    @requests << { messages: messages, model: model, tools: tools, options: options, session_id: session_id }
    step = @steps.length > 1 ? @steps.shift : @steps.first
    step = step.call(cancel_controller: cancel_controller, on_delta: on_delta, on_retry: on_retry) if step.respond_to?(:call)
    raise step if step.is_a?(Exception)

    payload = step.usage.source == :server ? { "usage" => { "prompt_tokens" => step.usage.prompt_tokens, "completion_tokens" => step.usage.completion_tokens } } : {}
    on_delta&.call(content: step.text, reasoning: step.reasoning, payload: payload)
    step
  end
end
