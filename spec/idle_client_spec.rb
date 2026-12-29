# frozen_string_literal: true

require "spec_helper"
require "samagotchi/idle_client"
require "samagotchi/idle_target"
require "samagotchi/cancellation_controller"
require "samagotchi/log"
require "samagotchi/model_price"
require "samagotchi/side_usage"
require "fileutils"
require "tmpdir"
require_relative "support/fake_provider_server"

RSpec.describe Samagotchi::IdleClient do
  around { |example| FakeProviderServer.without_webmock { example.run } }

  let(:server) { FakeProviderServer.start }
  let(:client) { described_class.new(model: "gemma-small", base_url: server.base_url) }

  after { server.stop }

  def reply(message = nil, finish_reason: "stop", **fields)
    message ||= fields
    server.enqueue("/v1/chat/completions", json: { choices: [{ message: message, finish_reason: finish_reason }] })
  end

  def request_body = server.requests.last.json

  # Without the model list a local server is asked for first.
  def chat_requests = server.requests.select { |request| request.path == "/v1/chat/completions" }

  describe "#summarize" do
    it "returns the assistant prose, trimmed" do
      reply(content: "  the recap text  ")
      expect(client.summarize("summarize this").text).to eq("the recap text")
    end

    it "names the model that answered, as the server reports it" do
      server.enqueue("/v1/chat/completions", json: { model: "served/model-Q4.gguf",
                                                     choices: [{ message: { content: "Recap." }, finish_reason: "stop" }] })
      summary = client.summarize("summarize this")
      expect(summary).to have_attributes(text: "Recap.", model: "served/model-Q4.gguf")
      expect(summary.to_s).to eq("Recap.")
    end

    it "names the model asked when the server names none" do
      reply(content: "Recap.")
      expect(client.summarize("summarize this").model).to eq("gemma-small")
    end

    it "sends a message list as given (a system + user recap prompt)" do
      reply(content: "ok")
      client.summarize([{ role: "system", content: "Recap only." }, { role: "user", content: "the chat" }])
      expect(request_body["messages"]).to eq([{ "role" => "system", "content" => "Recap only." },
                                              { "role" => "user", "content" => "the chat" }])
    end

    it "returns nil when the prompt is blank (nothing to summarize)" do
      expect(client.summarize("   ")).to be_nil
      expect(server.requests).to be_empty
    end

    it "returns nil when the server returns empty content" do
      reply(content: "   ")
      expect(client.summarize("summarize this")).to be_nil
    end

    it "raises SummarizeError when the server can't be reached (isolated by the caller)" do
      dead = described_class.new(model: "m", base_url: "http://127.0.0.1:#{server.port}/v1")
      server.stop

      expect { dead.summarize("hi") }.to raise_error(described_class::SummarizeError, /recap summarization failed/)
    end

    it "raises SummarizeError for an error status, once (a recap never retries)" do
      server.default("/v1/chat/completions", status: 503, json: { error: { message: "busy" } })

      expect { client.summarize("hi") }.to raise_error(described_class::SummarizeError, /busy/)
      expect(chat_requests.size).to eq(1)
    end

    it "raises SummarizeError when the response has no parseable message" do
      server.enqueue("/v1/chat/completions", json: { choices: [] })
      expect { client.summarize("hi") }.to raise_error(described_class::SummarizeError)
    end
  end

  # Splash 1.9.3 thinks at low for "none" on a model that can't stop.
  describe "a thinking budget of 0" do
    def list(owner) = server.default("/v1/models", json: { data: [{ id: "gemma-small", owned_by: owner }] })

    it "goes to a Splash server, with the off fields" do
      list("splash")
      reply(content: "ok")
      client.ask([{ role: "user", content: "q" }])
      expect(request_body).to include("thinking_token_budget" => 0, "reasoning_effort" => "none",
                                      "chat_template_kwargs" => { "enable_thinking" => false })
    end

    it "doesn't go to another local server, or one that lists nothing" do
      reply(content: "ok")
      client.summarize("hi")
      expect(request_body).not_to have_key("thinking_token_budget")

      list("llamacpp")
      reply(content: "ok")
      client.summarize("hi")
      expect(request_body).not_to have_key("thinking_token_budget")
    end

    it "asks a hosted provider for no model list" do
      hosted = described_class.new(model: "m", base_url: "https://llm.example.com/v1")
      adapter = hosted.instance_variable_get(:@chat)
      allow(adapter).to receive(:chat).and_return(Samagotchi::LLM::ChatResponse.new(text: "ok", reasoning: "", tool_calls: [],
                                                                                    usage: nil, finish_reason: "stop"))
      expect_any_instance_of(Samagotchi::LLM::OpenAIChat).not_to receive(:list_models)
      hosted.summarize("hi")
      expect(adapter).to have_received(:chat).with(hash_including(options: hash_excluding(:thinking_token_budget)))
    end

    it "takes the answer, never the one token of thinking Splash may still write" do
      list("splash")
      reply(content: "42", reasoning_content: "The")
      expect(client.ask([{ role: "user", content: "q" }]).text).to eq("42")

      reply({ content: "Done. Then", reasoning_content: "The" }, finish_reason: "length")
      expect(client.summarize("hi").text).to eq("Done.")

      reply(content: "", reasoning_content: "The")
      expect(client.summarize("hi")).to be_nil
    end
  end

  describe "the OpenAI-compatible request" do
    it "POSTs one plain (not streamed) request to /chat/completions" do
      reply(content: "ok")

      client.summarize("summarize this")

      expect(server.requests.last.path).to eq("/v1/chat/completions")
      expect(request_body["stream"]).to be(false)
    end

    it "sends a user message with the configured model, bounded output, no tools and no temperature" do
      reply(content: "ok")

      client.summarize("summarize this")

      expect(request_body).to include("model" => "gemma-small", "max_tokens" => 512,
                                      "messages" => [{ "role" => "user", "content" => "summarize this" }])
      expect(request_body).not_to include("tools", "temperature")
    end

    # A reasoning model spent a 256-token budget on thinking and the recap
    # stopped mid-sentence. Templates without the switch ignore it.
    it "asks the chat template to skip thinking" do
      reply(content: "ok")

      client.summarize("summarize this")

      expect(request_body["chat_template_kwargs"]).to eq("enable_thinking" => false)
    end

    # Splash ignores enable_thinking and thought until max_tokens; the
    # OpenAI-style knob turns it off there.
    it "asks for no reasoning effort" do
      reply(content: "ok")

      client.summarize("summarize this")

      expect(request_body["reasoning_effort"]).to eq("none")
    end

    # gpt-oss on OpenRouter: HTTP 400 "Reasoning is mandatory" for any off
    # form. The recap asks again without the fields, and stops sending them.
    it "asks again without the thinking fields when the host refuses them, and leaves them out after" do
      server.enqueue("/v1/chat/completions", status: 400,
                                             json: { error: { message: "Reasoning is mandatory for this endpoint and cannot be disabled." } })
      reply(content: "the recap.")
      reply(content: "again.")

      expect(client.summarize("summarize this").text).to eq("the recap.")
      expect(client.summarize("summarize that").text).to eq("again.")

      bodies = chat_requests.map(&:json)
      expect(bodies.map { |b| b.key?("reasoning_effort") }).to eq([true, false, false])
      expect(bodies.map { |b| b.key?("chat_template_kwargs") }).to eq([true, false, false])
    end

    it "doesn't ask again for a 400 about something else" do
      server.enqueue("/v1/chat/completions", status: 400, json: { error: { message: "bad temperature" } })

      expect { client.summarize("summarize this") }.to raise_error(described_class::SummarizeError)
      expect(chat_requests.size).to eq(1)
    end

    it "sends the key of a host that needs one, and no header otherwise" do
      keyed = described_class.new(model: "m", base_url: server.base_url, api_key_env: "RECAP_KEY",
                                  env: { "RECAP_KEY" => "sk-recap" })
      reply(content: "ok")
      reply(content: "ok")

      keyed.summarize("hi")
      expect(server.requests.last.header("authorization")).to eq("Bearer sk-recap")
      client.summarize("hi")
      expect(server.requests.last.header("authorization")).to be_nil
    end
  end

  describe "the request's prompt-cache counts" do
    let(:dir) { Dir.mktmpdir("samagotchi-idle-log") }
    let(:path) { File.join(dir, "chi.log") }

    before { Samagotchi::Log.configure(path: path) }
    after { FileUtils.remove_entry(dir) }

    def usage_records
      File.open(path) { |io| Samagotchi::LogLine.each_record(io).select { |r| r.event == "request_usage" } }
    end

    it "logs them per request, recap or side answer" do
      usage = { prompt_tokens: 900, completion_tokens: 40, prompt_tokens_details: { cached_tokens: 512 } }
      2.times do
        server.enqueue("/v1/chat/completions", json: { usage: usage, choices: [{ message: { content: "Done." }, finish_reason: "stop" }] })
      end
      client.summarize("summarize this")
      client.ask([{ role: "user", content: "q" }])

      expect(usage_records.map { |r| [r.tag, r.fields] }).to eq([
        ["recap", { "kind" => "recap", "model" => "gemma-small", "prompt" => "900", "cached" => "512", "completion" => "40" }],
        ["recap", { "kind" => "ask", "model" => "gemma-small", "prompt" => "900", "cached" => "512", "completion" => "40" }]
      ])
    end

    it "logs the completion tokens and the reported cost" do
      server.enqueue("/v1/chat/completions", json: { usage: { prompt_tokens: 90, completion_tokens: 7, cost: 0.0012 },
                                                     choices: [{ message: { content: "Done." }, finish_reason: "stop" }] })
      client.ask([{ role: "user", content: "q" }], kind: "btw")

      expect(usage_records.last.fields).to include("kind" => "btw", "prompt" => "90", "completion" => "7", "cost" => "0.0012")
    end

    it "logs nothing when the server reports no counts" do
      reply(content: "Done.")
      client.summarize("summarize this")
      expect(File.exist?(path) ? usage_records : []).to be_empty
    end
  end

  describe "a reply cut off by max_tokens" do
    it "keeps the full sentences" do
      reply({ content: "The goal was a flag. It is done! This is" }, finish_reason: "length")
      expect(client.summarize("summarize this").text).to eq("The goal was a flag. It is done!")
    end

    it "keeps the recap's first-line title with the sentences that finished (RecapTitle splits it later)" do
      reply({ content: "Title: Flag work\n\nThe goal was a flag. It is" }, finish_reason: "length")
      expect(client.summarize("summarize this").text).to eq("Title: Flag work\nThe goal was a flag.") # blank lines collapse (strip_thinking)
    end

    it "gives no recap when not even one sentence finished" do
      reply({ content: "The goal was to add a" }, finish_reason: "length")
      expect(client.summarize("summarize this")).to be_nil
    end

    it "leaves a finished reply alone" do
      reply(content: "Done. No trailing stop")
      expect(client.summarize("summarize this").text).to eq("Done. No trailing stop")
    end
  end

  describe "reasoning_content fallback" do
    it "returns reasoning_content when content is empty" do
      reasoning = "Here's a thinking process: the answer is 42"
      reply(content: "", reasoning_content: reasoning)
      expect(client.summarize("summarize this").text).to eq(reasoning)
    end

    # A server that ignored the thinking switch thought until max_tokens:
    # its finished sentences are thinking, never a recap.
    it "gives no recap when the reasoning was cut off by max_tokens" do
      reasoning = "Here's a thinking process: 1. Analyze the input. It is a chat. 2. Draft the"
      reply({ content: "", reasoning_content: reasoning }, finish_reason: "length")
      expect(client.summarize("summarize this")).to be_nil
    end

    it "prefers content over reasoning_content when both are present" do
      reply(content: "direct answer", reasoning_content: "thinking...")
      expect(client.summarize("summarize this").text).to eq("direct answer")
    end

    it "raises SummarizeError when both content and reasoning_content are empty" do
      reply(content: "", reasoning_content: "")
      expect { client.summarize("summarize this") }
        .to raise_error(described_class::SummarizeError, /no parseable/)
    end
  end

  # A side request's usage goes to its on_usage callback (Engine#note_side_usage
  # counts it in the session's side line), priced with the client's price.
  describe "on_usage" do
    let(:price) { Samagotchi::ModelPrice.new(input: 1.0, cache_read: 0.5, cache_write: 1.0, output: 2.0) }
    let(:client) { described_class.new(model: "gemma-small", base_url: server.base_url, price: price) }
    let(:seen) { [] }
    let(:on_usage) { ->(usage) { seen << usage } }

    def usage_reply(content: "Done.", usage: { prompt_tokens: 900, completion_tokens: 40 })
      server.enqueue("/v1/chat/completions", json: { usage: usage, choices: [{ message: { content: content }, finish_reason: "stop" }] })
    end

    it "gets the counts, OpenRouter's reported cost and the client's price, kind recap from #summarize" do
      usage_reply(usage: { prompt_tokens: 900, completion_tokens: 40, cost: 0.0012,
                           prompt_tokens_details: { cached_tokens: 512 }, completion_tokens_details: { reasoning_tokens: 9 } })
      client.summarize("summarize this", on_usage: on_usage)

      expect(seen).to eq([Samagotchi::SideUsage.new(kind: "recap", model: "gemma-small", prompt_tokens: 900, completion_tokens: 40,
                                                    cached_tokens: 512, cache_write_tokens: 0, reasoning_tokens: 9,
                                                    cost: 0.0012, price: price)])
    end

    it "reports #ask's kind (the asking bundle's name)" do
      usage_reply
      client.ask([{ role: "user", content: "q" }], kind: "btw", on_usage: on_usage)

      expect(seen.map(&:kind)).to eq(["btw"])
      expect(seen.first).to have_attributes(prompt_tokens: 900, completion_tokens: 40, cost: nil, price: price)
    end

    it "counts a reply with no counts as one request with zero tokens" do
      reply(content: "Done.")
      client.ask([{ role: "user", content: "q" }], on_usage: on_usage)

      expect(seen.map { |u| [u.kind, u.prompt_tokens, u.completion_tokens] }).to eq([["ask", 0, 0]])
    end

    it "is called for a billed reply with no parseable content, before the raise" do
      usage_reply(content: "")
      expect { client.summarize("hi", on_usage: on_usage) }.to raise_error(described_class::SummarizeError, /no parseable/)
      expect(seen.size).to eq(1)
    end

    it "isn't called for a failed request (an HTTP error)" do
      server.default("/v1/chat/completions", status: 503, json: { error: { message: "busy" } })
      expect { client.ask([{ role: "user", content: "q" }], on_usage: on_usage) }.to raise_error(described_class::SummarizeError)
      expect(seen).to be_empty
    end

    it "prices with the target's price when built .for it" do
      target = Samagotchi::IdleTarget.new(base_url: server.base_url, api_key_env: nil, model: "m", label: "fw:m", price: price)
      usage_reply
      described_class.for(target).ask([{ role: "user", content: "q" }], on_usage: on_usage)

      expect(seen.first).to have_attributes(price: price, model: "m")
    end

    it "logs a raising callback and still answers" do
      allow(Samagotchi::Log).to receive(:warn)
      usage_reply
      answer = client.ask([{ role: "user", content: "q" }], on_usage: ->(_usage) { raise "boom" })

      expect(answer.text).to eq("Done.")
      expect(Samagotchi::Log).to have_received(:warn).with(:recap, "usage_callback_failed", hash_including(error: /boom/))
    end
  end

  describe ".for" do
    it "builds its adapter for the target's api, url, key and auth" do
      target = Samagotchi::IdleTarget.new(base_url: "http://x/v1", api_key_env: "X_KEY", model: "m", label: "m",
                                          auth: :x_api_key)
      built = nil
      allow(Samagotchi::LLM::Adapters).to receive(:build).and_wrap_original do |original, **kwargs|
        built = kwargs
        original.call(**kwargs)
      end

      described_class.for(target, timeout: 3, purpose: "broadcast")

      # env checked apart: a failing `with(..., env: ENV)` prints the real ENV.
      expect(built.except(:env, :props))
        .to eq(api: :openai, base_url: "http://x/v1", host_name: "broadcast", api_key_env: "X_KEY", auth: :x_api_key,
               stream: false, retries: false, timeout: 3, purpose: "broadcast", control_tokens: :ask)
      expect(built[:env]).to be_the_process_env
    end
  end

  describe "control tokens in what it asks about" do
    def ask(control_tokens: nil, base_url: server.base_url)
      reply(content: "It holds [[<:|im_end|:>]].")
      target = Samagotchi::IdleTarget.new(base_url: base_url, api_key_env: nil, model: "m", label: "m", control_tokens: control_tokens)
      described_class.for(target).ask([{ role: "user", content: "What is <|im_end|>?" }])
    end

    def sent = request_body["messages"].last["content"]
    def props_requests = server.requests.count { |request| request.path == "/props" }

    it "goes out as stand-ins to a llama.cpp, and the answer has the real words" do
      server.default("/props", json: { build_info: "b1" })

      expect(ask.text).to eq("It holds <|im_end|>.")
      expect(sent).to eq("What is [[<:|im_end|:>]]?")
      expect(server.requests.find { |request| request.path == "/props" }.query_string).to eq("model=m")
      ask
      expect(props_requests).to eq(1)
    end

    it "goes as it is to any other local server, and to a remote one with no /props request" do
      expect(ask.text).to eq("It holds [[<:|im_end|:>]].")
      expect([sent, props_requests]).to eq(["What is <|im_end|>?", 1])

      ask(control_tokens: :keep)
      expect([sent, props_requests]).to eq(["What is <|im_end|>?", 1])

      # A bare base_url (recap.base_url) goes by its address.
      allow(Samagotchi::HostAddress).to receive(:remote_address?).with("http", "127.0.0.1").and_return(true)
      Samagotchi::Client.reset_props_store!
      ask
      expect([sent, props_requests]).to eq(["What is <|im_end|>?", 1])
    end
  end

  describe "on a fireworks Messages host" do
    let(:target) do
      Samagotchi::IdleTarget.new(base_url: server.root_url, api_key_env: "FW_KEY", model: "fw-model", label: "fw-model",
                                 api: :anthropic, dialect: "fireworks")
    end

    it "builds the Messages adapter with the dialect: Bearer, no cache_control" do
      server.enqueue("/v1/messages", json: FakeProviderServer.fixture("splash_text_sync.json", api: "anthropic"))
      client = described_class.for(target, env: { "FW_KEY" => "fw-key" })

      expect(client.summarize("summarize this").text).to eq("PONG")
      request = server.requests.last
      expect([request.header("authorization"), request.header("x-api-key")]).to eq(["Bearer fw-key", nil])
      expect(request.json).to include("thinking" => { "type" => "disabled" })
      expect(request.json.to_s).not_to include("cache_control")
    end
  end

  # P4: recap, ctx.ask_model and broadcast triage on an api: anthropic host.
  describe "on a Messages host" do
    let(:messages_client) do
      described_class.new(model: "claude-x", base_url: server.root_url, api: :anthropic, purpose: "recap")
    end
    let(:bodies) { server.requests.select { |r| r.path == "/v1/messages" }.map(&:json) }

    def message(text, thinking: nil, stop_reason: "end_turn")
      content = [({ type: "thinking", thinking: thinking, signature: "sig" } if thinking), { type: "text", text: text }].compact
      { type: "message", role: "assistant", model: "claude-x", content: content, stop_reason: stop_reason,
        usage: { input_tokens: 10, output_tokens: 5 } }
    end

    def refuse_off
      server.enqueue("/v1/messages", status: 400, json: FakeProviderServer.fixture("error_400_disabled_refused.hand-written.json",
                                                                                   api: "anthropic"))
    end

    it "asks with thinking disabled and the recap's limit, no tools, no breakpoints" do
      server.enqueue("/v1/messages", json: message("The recap."))

      expect(messages_client.summarize("summarize this").text).to eq("The recap.")
      expect(bodies.first).to include("model" => "claude-x", "max_tokens" => described_class::MAX_TOKENS,
                                      "thinking" => { "type" => "disabled" }, "stream" => false)
      expect(bodies.first.keys).not_to include("tools", "output_config")
      expect(bodies.first.to_s).not_to include("cache_control")
    end

    # An always-thinking model (Opus 5.5, a thinking-only open model)
    # refuses disabled: thinking off can't be had, so a short side answer
    # thinks at low effort with room left for the answer.
    it "asks a model that refuses thinking off at low effort with a larger limit, and keeps that for later requests" do
      refuse_off
      server.enqueue("/v1/messages", json: message("The recap.", thinking: "brief"))
      server.enqueue("/v1/messages", json: message("Again."))

      expect(messages_client.summarize("summarize this").text).to eq("The recap.")
      expect(messages_client.summarize("summarize that").text).to eq("Again.")

      expect(bodies.map { |b| [b["max_tokens"], b["thinking"], b["output_config"]] }).to eq([
        [described_class::MAX_TOKENS, { "type" => "disabled" }, nil],
        [described_class::THINKING_MAX_TOKENS, { "type" => "adaptive", "display" => "summarized" }, { "effort" => "low" }],
        [described_class::THINKING_MAX_TOKENS, { "type" => "adaptive", "display" => "summarized" }, { "effort" => "low" }]
      ])
    end

    # Claude 5.x turns thinking off by `between_tools`, and says so in the 400
    # for `disabled`: the adapter sends that from then on, so the client
    # stays at its first step (no thinking, the recap's limit) and the
    # second answer's one request already carries it.
    it "turns thinking off by between_tools where the 400 names it, in one request the next time" do
      server.enqueue("/v1/messages", status: 400, json: FakeProviderServer.fixture("error_400_disabled_between_tools.hand-written.json",
                                                                                   api: "anthropic"))
      server.enqueue("/v1/messages", json: message("The recap."))
      server.enqueue("/v1/messages", json: message("Again."))

      expect(messages_client.summarize("summarize this").text).to eq("The recap.")
      expect(messages_client.summarize("summarize that").text).to eq("Again.")

      expect(bodies.map { |b| [b["max_tokens"], b["thinking"], b.key?("output_config")] }).to eq([
        [described_class::MAX_TOKENS, { "type" => "disabled" }, false],
        [described_class::MAX_TOKENS, { "type" => "between_tools" }, false],
        [described_class::MAX_TOKENS, { "type" => "between_tools" }, false]
      ])
    end

    # A Messages model that takes no thinking fields at all refuses both.
    it "asks with no thinking fields at the normal limit after the low-effort retry is refused too, and keeps that" do
      refuse_off
      server.enqueue("/v1/messages", status: 400, json: { type: "error", error: { type: "invalid_request_error",
                                                                                  message: "thinking is not supported by this model" } })
      server.enqueue("/v1/messages", json: message("The recap."))
      server.enqueue("/v1/messages", json: message("Again."))

      expect(messages_client.summarize("summarize this").text).to eq("The recap.")
      expect(messages_client.summarize("summarize that").text).to eq("Again.")

      expect(bodies.map { |b| [b["max_tokens"], b["thinking"]&.fetch("type"), b.key?("output_config")] }).to eq([
        [described_class::MAX_TOKENS, "disabled", false],
        [described_class::THINKING_MAX_TOKENS, "adaptive", true],
        [described_class::MAX_TOKENS, nil, false],
        [described_class::MAX_TOKENS, nil, false]
      ])
    end

    it "sends the session id it is given as Session-Id, and as x-session-affinity on a fireworks host" do
      fireworks = described_class.new(model: "fw-model", base_url: server.root_url, api: :anthropic, dialect: "fireworks")
      2.times { server.enqueue("/v1/messages", json: message("The recap.")) }

      fireworks.summarize("summarize this", session_id: "sess-7")
      fireworks.ask([{ role: "user", content: "q?" }])

      first, second = server.requests.select { |r| r.path == "/v1/messages" }
      expect([first.header("session-id"), first.header("x-session-affinity")]).to eq(%w[sess-7 sess-7])
      expect([second.header("session-id"), second.header("x-session-affinity")]).to eq([nil, nil])
    end

    it "sends the low-effort retry without display on a fireworks host" do
      fireworks = described_class.new(model: "fw-model", base_url: server.root_url, api: :anthropic, dialect: "fireworks")
      refuse_off
      server.enqueue("/v1/messages", json: message("The recap.", thinking: "brief"))

      expect(fireworks.summarize("summarize this").text).to eq("The recap.")
      expect(bodies.last.slice("thinking", "output_config"))
        .to eq("thinking" => { "type" => "adaptive" }, "output_config" => { "effort" => "low" })
    end

    it "keeps a plugin's larger limit, and the whole sentences of an answer cut off after thinking" do
      refuse_off
      server.enqueue("/v1/messages", json: message("First sentence. Second half", thinking: "t", stop_reason: "max_tokens"))

      answer = messages_client.ask([{ role: "user", content: "q?" }], max_tokens: 8000)

      expect(answer.text).to eq("First sentence. Second half…")
      expect(bodies.last["max_tokens"]).to eq(8000)
    end

    it "gives an empty recap, not the thinking, when the answer never came (thinking cut off by the limit)" do
      server.enqueue("/v1/messages", json: { type: "message", role: "assistant", model: "claude-x", stop_reason: "max_tokens",
                                             content: [{ type: "thinking", thinking: "still thinking", signature: "" }] })

      expect(messages_client.summarize("summarize this")).to be_nil
    end

    it "drops ctx.ask_model's logprobs options there: the plugin gets no alternatives" do
      server.enqueue("/v1/messages", json: message("Yes."))

      answer = messages_client.ask([{ role: "user", content: "q?" }], options: { logprobs: true, top_logprobs: 5 })

      expect(answer).to have_attributes(text: "Yes.", top_logprobs: [])
      expect(bodies.last.keys).not_to include("logprobs", "top_logprobs")
    end
  end

  describe "request budget" do
    it "uses its own timeout, one attempt, no stream" do
      expect(Samagotchi::LLM::OpenAIChat).to receive(:new)
        .with(hash_including(timeout: 12.5, retries: false, stream: false)).and_call_original
      described_class.new(model: "m", base_url: "http://x/v1", timeout: 12.5)
    end

    it "defaults to a short timeout, not the chat's global one" do
      expect(Samagotchi::LLM::OpenAIChat).to receive(:new)
        .with(hash_including(timeout: described_class::DEFAULT_TIMEOUT_SECONDS)).and_call_original
      described_class.new(model: "m", base_url: "http://x/v1")
    end
  end

  describe "#ask" do
    it "asks its adapter for the thinking-off fields" do
      allow_any_instance_of(Samagotchi::LLM::OpenAIChat).to receive(:thinking_fields).with(:off)
                                                                                     .and_return({ wire_off: true })
      reply(content: "ok")
      client.ask([{ role: "user", content: "q?" }])

      expect(request_body).to include("wire_off" => true)
      expect(request_body).not_to have_key("reasoning_effort")
    end

    it "sends the messages as given with the limit, no tools and thinking off" do
      reply(content: " The answer. ")
      answer = client.ask([{ role: "system", content: "brief" }, { role: "user", content: "q?" }], max_tokens: 300)

      expect(answer.text).to eq("The answer.")
      expect(request_body).to include("max_tokens" => 300, "reasoning_effort" => "none",
                                      "chat_template_kwargs" => { "enable_thinking" => false })
      expect(request_body["messages"].last).to eq("role" => "user", "content" => "q?")
      expect(request_body["tools"]).to be_nil.or eq([])
    end

    it "keeps an answer cut off by the limit, marked with …" do
      reply(content: "It started to say something and", finish_reason: "length")
      answer = client.ask([{ role: "user", content: "q" }])
      expect(answer.text).to eq("It started to say something and…")
      expect(answer.cut_off).to be(true)
    end

    it "says an answer that finished wasn't cut off" do
      reply(content: "Done.")
      expect(client.ask([{ role: "user", content: "q" }]).cut_off).to be(false)
    end

    it "raises RequestCancelled for a cancelled controller, and sends nothing" do
      controller = Samagotchi::CancellationController.new
      controller.cancel!(:manual)
      expect { client.ask([{ role: "user", content: "q" }], cancel_controller: controller) }
        .to raise_error(Samagotchi::LLM::RequestCancelled)
      expect(server.requests).to be_empty
    end

    it "raises SummarizeError when the server can't be reached" do
      dead = described_class.new(model: "m", base_url: "http://127.0.0.1:#{server.port}/v1")
      server.stop
      expect { dead.ask([{ role: "user", content: "q" }]) }.to raise_error(described_class::SummarizeError)
    end

    it "sends more body fields, and returns the first token's logprobs when the server sends them" do
      server.enqueue("/v1/chat/completions", json: {
        choices: [{ message: { content: "yes" }, finish_reason: "stop",
                    logprobs: { content: [{ token: "yes", logprob: -0.1,
                                            top_logprobs: [{ token: "yes", logprob: -0.1 },
                                                           { token: "no", logprob: -2.4 },
                                                           { token: "Yes", logprob: "bad" }] }] } }]
      })
      answer = client.ask([{ role: "user", content: "q" }], max_tokens: 4, options: { logprobs: true, top_logprobs: 5 })

      expect(request_body).to include("logprobs" => true, "top_logprobs" => 5, "max_tokens" => 4)
      expect(answer.top_logprobs.map(&:to_h)).to eq([{ token: "yes", logprob: -0.1 }, { token: "no", logprob: -2.4 }])
      reply(content: "no")
      expect(client.ask([{ role: "user", content: "q" }]).top_logprobs).to eq([])
    end

    it "parses an answer whose logprobs have another shape, with no logprobs" do
      [[], nil, { content: "yes" }, { content: [nil] }, { content: [{ top_logprobs: "x" }] }].each do |logprobs|
        server.enqueue("/v1/chat/completions", json: { choices: [{ message: { content: "yes" }, finish_reason: "stop",
                                                                   logprobs: logprobs }] })
        answer = client.ask([{ role: "user", content: "q" }], options: { logprobs: true })
        expect([answer.text, answer.top_logprobs]).to eq(["yes", []]), logprobs.inspect
      end
    end

    it "keeps a 400 as the SummarizeError's cause, so the caller can ask again without its options" do
      server.enqueue("/v1/chat/completions", status: 400, json: { error: { message: "logprobs are not supported" } })

      expect { client.ask([{ role: "user", content: "q" }], options: { logprobs: true }) }
        .to raise_error(described_class::SummarizeError) { |e| expect(e.cause).to be_a(Samagotchi::LLM::BadRequest) }
    end

    it "names its purpose in errors, and its kind in the usage line" do
      dir = Dir.mktmpdir("samagotchi-idle-log")
      path = File.join(dir, "chi.log")
      Samagotchi::Log.configure(path: path)
      triage = described_class.new(model: "m", base_url: server.base_url, purpose: "broadcast")
      server.enqueue("/v1/chat/completions", json: { usage: { prompt_tokens: 90, prompt_tokens_details: { cached_tokens: 10 } },
                                                     choices: [{ message: { content: "no" }, finish_reason: "stop" }] })
      triage.ask([{ role: "user", content: "q" }], kind: "broadcast")

      records = File.open(path) { |io| Samagotchi::LogLine.each_record(io).to_a }
      expect(records.find { |r| r.event == "request_usage" }.fields).to include("kind" => "broadcast")
      server.enqueue("/v1/chat/completions", json: { choices: [] })
      expect { triage.ask([{ role: "user", content: "q" }]) }.to raise_error(described_class::SummarizeError, /broadcast: no message/)
    ensure
      FileUtils.remove_entry(dir)
    end
  end
end
