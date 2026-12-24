# frozen_string_literal: true

require "spec_helper"
require "json"
require "samagotchi/llm/chat_loop"
require "samagotchi/llm/anthropic_messages"
require "samagotchi/llm_context_batch"
require_relative "support/fake_provider_server"
require_relative "support/test_kernel"
require_relative "support/fake_chat_adapter"

# messages-edit P2: a step dropped inside a running turn (P1's checks 9 and
# 10). The drop is saved through LLMContextBatch on the running turn's
# conversation (the loop's llm_context_turn) while a later call runs, as a
# plugin's hook would; the next request leaves the step out.
RSpec.describe "A step dropped in a running turn" do
  around { |example| FakeProviderServer.without_webmock { example.run } }

  # Drops +steps+ (their step refs) when the call running +at+ (its command) runs.
  def kernel_dropping(steps, at:, note:)
    kernel = test_kernel
    allow(kernel).to receive(:strip_model_thought) { |text| text.to_s }
    allow(kernel.tool_host).to receive(:dispatch_tool_call) do |call|
      if call[:content] == at
        request = Samagotchi::LLMContextBatch::Request.new(
          ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: steps.map { |id| "step:#{id}" })], note: note
        )
        result = Samagotchi::LLMContextBatch.call(kernel.tool_host.llm_context_turn.conversation, request, actor: "plugin:loop-guard")
        raise "refused #{result.refused}" unless result.refused.empty?
      end
      { output: "[execute] out of #{call[:content]}", activity: { action: "ran", tool: "execute", params: nil, status: "ok" } }
    end
    kernel
  end

  describe "api: openai" do
    it "leaves the middle step out of the next request, its note on t1; the stored turn keeps it" do
      kernel = kernel_dropping(["t2"], at: "ls spec", note: "dup listing")
      adapter = FakeChatAdapter.new(FakeChatAdapter.tools(["t1", "execute", { "command" => "ls" }]),
                                    FakeChatAdapter.tools(["t2", "execute", { "command" => "ls lib" }]),
                                    FakeChatAdapter.tools(["t3", "execute", { "command" => "ls spec" }]),
                                    FakeChatAdapter.text("3 files"))
      loop_ = Samagotchi::LLM::ChatLoop.new(kernel: kernel, adapter: adapter, sleeper: ->(_) {})
      result = loop_.complete(messages: [{ role: "user", content: "count" }], model_name: "m", max_iterations: 10,
                              context: run_context(settings: kernel.tool_host.turn_settings, tools: kernel.tool_host.tools))

      fourth = adapter.requests[3][:messages]
      expect(fourth.to_s).not_to include("ls lib")
      expect(fourth.find { |m| m[:tool_call_id] == "t1" }[:content])
        .to end_with("(dropped by loop-guard: dup listing · 1 step after this result left out)")
      expect(result.conversation.map { |e| e[:tool_call_id] }).to include("t2")
      expect(result.conversation.none? { |e| e.key?(:left_out) }).to be(true)
    end

    it "sends nothing of a first step dropped (no result before it)" do
      kernel = kernel_dropping(["t1"], at: "ls lib", note: "noise")
      adapter = FakeChatAdapter.new(FakeChatAdapter.tools(["t1", "execute", { "command" => "ls" }]),
                                    FakeChatAdapter.tools(["t2", "execute", { "command" => "ls lib" }]),
                                    FakeChatAdapter.text("done"))
      loop_ = Samagotchi::LLM::ChatLoop.new(kernel: kernel, adapter: adapter, sleeper: ->(_) {})
      loop_.complete(messages: [{ role: "user", content: "count" }], model_name: "m", max_iterations: 10,
                     context: run_context(settings: kernel.tool_host.turn_settings, tools: kernel.tool_host.tools))

      third = adapter.requests[2][:messages]
      expect(third.map { |m| m[:role] }).to eq(%w[user assistant tool])
      expect(third.to_s).not_to include("dropped by")
    end
  end

  describe "api: anthropic, thinking on" do
    let(:server) { FakeProviderServer.start.tap { |s| s.default("/v1/models", json: { data: [] }) } }
    let(:adapter) { Samagotchi::LLM::AnthropicMessages.new(base_url: server.root_url, host_name: "msg", env: {}, retries: false) }

    after { server.stop }

    def sse(data) = "event: #{data[:type]}\ndata: #{JSON.generate(data)}\n\n"

    def start(id, transformations: nil)
      message = { id: "msg_#{id}", type: "message", role: "assistant", model: "claude-sonnet-5-5", content: [],
                  stop_reason: nil, usage: { input_tokens: 10, output_tokens: 1 } }
      message[:input_transformations] = transformations if transformations
      sse(type: "message_start", message: message)
    end

    def thinking(sig, text)
      [sse(type: "content_block_start", index: 0, content_block: { type: "thinking", thinking: "", signature: "" }),
       sse(type: "content_block_delta", index: 0, delta: { type: "thinking_delta", thinking: text }),
       sse(type: "content_block_delta", index: 0, delta: { type: "signature_delta", signature: sig }),
       sse(type: "content_block_stop", index: 0)].join
    end

    def tool_step(sig, id, command)
      [start(id), thinking(sig, "thinking before #{id}"),
       sse(type: "content_block_start", index: 1, content_block: { type: "tool_use", id: id, name: "execute", input: {} }),
       sse(type: "content_block_delta", index: 1, delta: { type: "input_json_delta", partial_json: JSON.generate(command: command) }),
       sse(type: "content_block_stop", index: 1),
       sse(type: "message_delta", delta: { stop_reason: "tool_use" }, usage: { output_tokens: 20 }),
       sse(type: "message_stop")].join
    end

    def text_step(sig, text, transformations: nil)
      [start("text", transformations: transformations), thinking(sig, "final thought"),
       sse(type: "content_block_start", index: 1, content_block: { type: "text", text: "" }),
       sse(type: "content_block_delta", index: 1, delta: { type: "text_delta", text: text }),
       sse(type: "content_block_stop", index: 1),
       sse(type: "message_delta", delta: { stop_reason: "end_turn" }, usage: { output_tokens: 5 }),
       sse(type: "message_stop")].join
    end

    def bodies = server.requests.select { |r| r.path == "/v1/messages" }.map(&:json)

    def summary(body)
      body["messages"].map do |m|
        "#{m["role"]}: " + m["content"].map do |b|
          case b["type"]
          when "thinking" then "thinking(#{b["signature"]})"
          when "tool_use" then "tool_use(#{b["id"]})"
          when "tool_result" then "tool_result(#{b["tool_use_id"]}#{" +note" if b["content"].to_s.include?("dropped by")})"
          when "text" then "text(#{b["text"][0, 30].inspect})"
          else b["type"]
          end
        end.join(", ")
      end
    end

    def run!(kernel, before_request: nil)
      loop_ = Samagotchi::LLM::ChatLoop.new(kernel: kernel, adapter: adapter, sleeper: ->(_) {})
      if before_request
        # Before each request (as a before_generation hook would): the
        # conversation the request is built from.
        allow(loop_).to receive(:apply_llm_context!).and_wrap_original do |original, conversation, **options|
          before_request.call(conversation)
          original.call(conversation, **options)
        end
      end
      settings = kernel.tool_host.turn_settings.with(reasoning_history: :turn)
      loop_.complete(messages: [{ role: "user", content: "count" }], model_name: "claude-sonnet-5-5", max_iterations: 10,
                     context: run_context(settings: settings, tools: kernel.tool_host.tools))
    end

    it "leaves the middle step out: a valid body, thinking first; a signature 400 then drop_block settles it" do
      server.enqueue("/v1/messages", sse: tool_step("sig-1", "t1", "ls"))
      server.enqueue("/v1/messages", sse: tool_step("sig-2", "t2", "ls lib"))
      server.enqueue("/v1/messages", sse: tool_step("sig-3", "t3", "ls spec"))
      refusal = JSON.parse(FakeProviderServer.fixture("error_400_signature_other_conversation.hand-written.json", api: "anthropic")
                                             .then { |t| t.is_a?(String) ? t : t.to_json })
      refusal["error"]["message"] = refusal["error"]["message"].sub("messages.5", "messages.3")
      server.enqueue("/v1/messages", status: 400, json: refusal)
      server.enqueue("/v1/messages", sse: text_step("sig-4", "3 files",
                                                    transformations: [{ type: "thinking_dropped", path: "messages.3.content.0",
                                                                        reason: "prefix_binding_mismatch" }]))
      result = run!(kernel_dropping(["t2"], at: "ls spec", note: "dup listing"))

      expect(summary(bodies[3])).to eq(["user: text(\"count\")", "assistant: thinking(sig-1), tool_use(t1)",
                                        "user: tool_result(t1 +note)", "assistant: thinking(sig-3), tool_use(t3)",
                                        "user: tool_result(t3)"])
      expect(bodies[4]["thinking"]).to include("block_binding" => { "prefix_mismatch_behavior" => "drop_block" })
      t3 = result.conversation.find { |e| Array(e[:tool_calls]).any? { |c| c[:id] == "t3" } }
      expect(t3[:anthropic_content].map { |x| x["type"] }).not_to include("thinking")
      t2 = result.conversation.find { |e| Array(e[:tool_calls]).any? { |c| c[:id] == "t2" } }
      expect(t2[:anthropic_content].filter_map { |x| x["signature"] }).to eq(["sig-2"])
    end

    it "ends the body on the user message when every step of the turn is left out" do
      server.enqueue("/v1/messages", sse: tool_step("sig-1", "t1", "ls"))
      server.enqueue("/v1/messages", sse: tool_step("sig-2", "t2", "ls lib"))
      server.enqueue("/v1/messages", sse: text_step("sig-3", "ok"))
      kernel = test_kernel
      allow(kernel).to receive(:strip_model_thought) { |text| text.to_s }
      allow(kernel.tool_host).to receive(:dispatch_tool_call) do |call|
        { output: "[execute] out of #{call[:content]}", activity: { action: "ran", tool: "execute", params: nil, status: "ok" } }
      end
      drop_all = lambda do |conversation|
        next unless conversation.count { |entry| entry[:role].to_s == "tool_response" } == 2
        next if conversation.any? { |entry| entry[:edits] }

        request = Samagotchi::LLMContextBatch::Request.new(
          ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: %w[step:t1 step:t2])], note: "noise"
        )
        Samagotchi::LLMContextBatch.call(conversation, request, actor: "plugin:loop-guard")
      end
      run!(kernel, before_request: drop_all)

      expect(summary(bodies[2])).to eq(["user: text(\"count\")"])
    end
  end
end
