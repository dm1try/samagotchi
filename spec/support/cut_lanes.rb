# frozen_string_literal: true

require "json"
require_relative "fake_chat_adapter"
require_relative "fake_provider_server"
require_relative "test_backend"

# A model host for chi's own cut (llm_context_cut_turn_spec): it plays a
# queue of steps and refuses a request over +limit+ tokens as too long (the
# step waits then). One lane per loop, each behind a real Engine.
#
# A step is {id:, read: path} (one tool call), {id:, run: command, say: text}
# or a String (the answer). The tokens are the request's own text / 4; the
# chat and the Messages lanes report them, as their hosts do.
module CutLanes
  CHARS_PER_TOKEN = 4

  class Lane
    include RSpec::Mocks::ExampleMethods

    attr_reader :steps, :requests, :refused
    attr_accessor :limit

    def initialize(limit)
      @limit = limit
      @steps = []
      @requests = []
      @refused = []
    end

    # The tokens of the requests that got an answer.
    def sizes = (requests - refused).map { |text| tokens(text) }

    def model = "m"

    def stop = nil

    private

    def tokens(text) = text.length / CHARS_PER_TOKEN

    # The step that answers +text+, or nil for a refusal.
    def step_for(text)
      requests << text
      return steps.shift || "Done." if tokens(text) <= limit

      refused << text
      nil
    end

    def call_of(step) = step[:read] ? ["read", { "path" => step[:read] }] : ["execute", { "command" => step[:run] }]

    def refusal
      Samagotchi::LLM::BadRequest.new("default: HTTP 400: too long", host: "default", status: 400, context_overflow: true)
    end
  end

  # api: openai, the ChatLoop.
  class Chat < Lane
    def engine(**host)
      adapter = FakeChatAdapter.new(->(**) { answer(adapter.requests.last) })
      registry = Samagotchi::HostRegistry.new(hosts_config: { "default" => { host: "localhost", port: 8080, api: :openai, models: {}, **host } })
      allow(registry).to receive(:adapter_for).and_return(adapter)
      Samagotchi::Engine.new(client: TestBackend.instance_method(:test_client).bind_call(self), host_registry: registry, model_name: "m")
    end

    # Each tool call's id with its result's, in the order sent.
    def pairs(text)
      messages = JSON.parse(text)["messages"]
      [messages.flat_map { |message| Array(message["tool_calls"]).map { |call| call["id"] || call.dig("function", "id") } },
       messages.select { |message| message["role"] == "tool" }.map { |message| message["tool_call_id"] }]
    end

    def texts(text) = JSON.parse(text)["messages"].map { |message| message["content"].to_s }

    private

    def answer(request)
      text = JSON.generate(request.slice(:messages, :tools))
      step = step_for(text)
      raise refusal unless step

      usage = Samagotchi::LLM::Usage.from_payload({ "usage" => { "prompt_tokens" => tokens(text), "completion_tokens" => 10 } })
      return FakeChatAdapter.text(step, usage: usage) if step.is_a?(String)

      FakeChatAdapter.tools([step[:id], *call_of(step)], text: step[:say].to_s).with(usage: usage)
    end
  end

  # api: anthropic, the ChatLoop with the Messages adapter over HTTP.
  class Messages < Lane
    PATH = "/v1/messages"

    def engine(**host)
      @server = FakeProviderServer.start
      @server.default("/v1/models", json: { data: [] })
      @server.respond(PATH) { |request| answer(request.body) }
      registry = Samagotchi::HostRegistry.new(hosts_config: { "default" => { url: @server.root_url, api: :anthropic, remote: true, **host } })
      Samagotchi::Engine.new(host_registry: registry, model_name: model)
    end

    def model = "default:claude-x"

    def stop = @server&.stop

    def pairs(text)
      blocks = JSON.parse(text)["messages"].flat_map { |message| Array(message["content"]).grep(Hash) }
      [blocks.select { |block| block["type"] == "tool_use" }.map { |block| block["id"] },
       blocks.select { |block| block["type"] == "tool_result" }.map { |block| block["tool_use_id"] }]
    end

    def texts(text)
      JSON.parse(text)["messages"].flat_map do |message|
        Array(message["content"]).map do |block|
          if block.is_a?(Hash)
            block["text"] || Array(block["content"]).map { |part| part.is_a?(Hash) ? part["text"] : part }.join
          else
            block
          end
        end
      end
    end

    private

    def answer(body)
      step = step_for(body)
      unless step
        return { status: 400, json: { type: "error", error: { type: "invalid_request_error",
                                                              message: "prompt is too long: #{tokens(body)} tokens > #{limit} maximum" } } }
      end
      { sse: events(step, tokens(body)).map { |event| "event: #{event[:type]}\ndata: #{JSON.generate(event)}\n\n" }.join }
    end

    def events(step, used)
      said = step.is_a?(String) ? step : step[:say]
      blocks = []
      blocks << [{ type: "text", text: "" }, { type: "text_delta", text: said }] if said
      if step.is_a?(Hash)
        name, input = call_of(step)
        blocks << [{ type: "tool_use", id: step[:id], name: name, input: {} }, { type: "input_json_delta", partial_json: JSON.generate(input) }]
      end
      [{ type: "message_start", message: { id: "msg_1", type: "message", role: "assistant", model: "claude-x", content: [],
                                           usage: { input_tokens: used, output_tokens: 1 } } },
       *blocks.each_with_index.flat_map do |(block, delta), index|
         [{ type: "content_block_start", index: index, content_block: block }, { type: "content_block_delta", index: index, delta: delta },
          { type: "content_block_stop", index: index }]
       end,
       { type: "message_delta", delta: { stop_reason: step.is_a?(Hash) ? "tool_use" : "end_turn" }, usage: { output_tokens: 10 } },
       { type: "message_stop" }]
    end
  end

  # The raw prompt (/completion), the KernelLoop.
  class Native < Lane
    include TestBackend

    def engine(**host)
      client = test_client(context_window: nil)
      allow(client).to receive(:complete) { |prompt, on_chunk: nil, **| answer(prompt, on_chunk) }
      registry = Samagotchi::HostRegistry.new(hosts_config: { "default" => { host: "localhost", port: 8080, models: {}, **host } })
      allow(registry).to receive(:client_for).and_return(client) if registry.respond_to?(:client_for)
      Samagotchi::Engine.new(client: client, host_registry: registry, model_name: "m", profile: "qwen36")
    end

    # The raw prompt names no ids: how many calls and results follow its system message.
    def pairs(text) = texts(text).drop(1).then { |parts| [parts.sum { |part| part.scan("</tool_call>").size }, parts.sum { |part| part.scan("</tool_response>").size }] }

    # The prompt's finished messages (its last, open cue left out).
    def texts(text) = text.split("<|im_start|>").select { |part| part.include?("<|im_end|>") }

    private

    def answer(prompt, on_chunk)
      step = step_for(prompt)
      raise refusal unless step

      text = step.is_a?(String) ? step : native_call(step)
      on_chunk&.call(content: text, payload: { "content" => text })
      text
    end

    def native_call(step)
      name, arguments = call_of(step)
      key, value = arguments.first
      "#{step[:say]}<tool_call>\n<function=#{name}>\n<parameter=#{key}>\n#{value}\n</parameter>\n</function>\n</tool_call>"
    end
  end

  ALL = { "the chat loop" => Chat, "the chat loop on Anthropic's Messages" => Messages, "the native loop" => Native }.freeze
end
