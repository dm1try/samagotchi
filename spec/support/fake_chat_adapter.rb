# frozen_string_literal: true

require "samagotchi/llm/openai_chat"
require "samagotchi/thinking"

# Stands in for LLM::OpenAIChat in chat-loop specs: answers #chat with queued
# steps (a ChatResponse, an exception to raise, or a proc called with
# cancel_controller:, on_delta:, on_retry: that returns either), streaming each
# response's reasoning and text as one delta. The last step repeats, until
# #enqueue adds more. Records every request (#message_text and #tool_names
# read one).
#
# It stands in for a host's adapter too (test_backend's chat_engine): it
# lists no models, so nothing of a model is known from the host.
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

  # More steps, after those not answered yet (a repeated last step makes way).
  def enqueue(*steps)
    @steps.clear if @repeating
    @repeating = false
    @steps.concat(steps)
  end

  # A request's messages as text (a parts list's text parts), the system
  # prompt first; the last request's by default.
  def message_text(request = requests.last)
    request[:messages].flat_map { |message| message[:content].is_a?(Array) ? message[:content].map { |part| part[:text] } : message[:content] }
                      .compact.join("\n\n")
  end

  # The names of the tools a request declares.
  def tool_names(request = requests.last) = request[:tools].map { |tool| tool.dig(:function, :name) }

  # What LLM::ModelListing answers for an empty list.
  def list_models(**) = []
  def models_if_fresh = []
  def context_window(model:) = nil
  def image_input(model:) = nil
  def settled_efforts(_model) = nil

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
    @repeating = @steps.length == 1
    step = @repeating ? @steps.first : @steps.shift
    step = step.call(cancel_controller: cancel_controller, on_delta: on_delta, on_retry: on_retry) if step.respond_to?(:call)
    raise step if step.is_a?(Exception)

    payload = step.usage.source == :server ? { "usage" => { "prompt_tokens" => step.usage.prompt_tokens, "completion_tokens" => step.usage.completion_tokens } } : {}
    on_delta&.call(content: step.text, reasoning: step.reasoning, payload: payload)
    step
  end
end
