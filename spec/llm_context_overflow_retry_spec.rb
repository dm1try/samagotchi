# frozen_string_literal: true

require "spec_helper"
require "samagotchi/kernel_loop"
require "samagotchi/llm/anthropic_messages"
require "samagotchi/llm/chat_loop"
require "samagotchi/llm/openai_chat"
require "samagotchi/client"
require "samagotchi/hooks"
require "tmpdir"
require_relative "support/fake_chat_adapter"
require_relative "support/fake_provider_server"
require_relative "support/test_backend"
require_relative "support/test_kernel"

# A request the host refuses as too long, while context trims wait: both
# loops apply them all and ask the same step once more (LLMContextPass).
RSpec.describe Samagotchi::LLMContextPass, "the overflow retry" do
  let(:dir) { Dir.mktmpdir("chi-overflow") }
  let(:big) { (1..200).map { |n| "#{n}: line #{n} of the cart" }.join("\n") }
  let(:file) { File.join(dir, "cart.rb").tap { |path| File.write(path, "#{big}\n") } }
  let(:other) { File.join(dir, "other.rb").tap { |path| File.write(path, "x\n") } }
  let(:start) { [{ role: "system", content: "You are chi." }, { role: "user", content: "go" }] }
  let(:stub_line) { "[read] #{file}: superseded by a later read" }
  # What a turn left: its events, each request's text, its retry sampling, and its result or error.
  let(:ran) { Struct.new(:events, :sent, :temperatures, :result, :error, keyword_init: true) }
  let(:queued) { [] }
  let(:kernel_hooks) { nil }

  after { FileUtils.remove_entry(dir) }

  def overflow(message = "main: HTTP 400: too long")
    Samagotchi::LLM::BadRequest.new(message, host: "main", status: 400, context_overflow: true)
  end

  def strategy(rule = :turn_end, layers: [:stale], **fields)
    Samagotchi::LLMContextStrategy::Resolved.new(layers: layers, strategy: layers, source: :config, apply: rule,
                                                 protect_steps: 0, stale_edits: false, **fields)
  end

  def under(llm_context, **settings)
    run_context(settings: Samagotchi::LLM::TurnSettings.none.with(llm_context: llm_context, **settings),
                tools: Samagotchi::Tools::Builtins.default)
  end

  def rows(turn) = turn.events.select { |event| event[:type] == :llm_context_edited }.map { |event| event[:why] }
  def retries(turn) = turn.events.select { |event| event[:type] == :generation_retrying }
  def results(conversation) = conversation.count { |entry| entry[:role] == "tool_response" }

  # A step: :read (the big file), :other, a text, an error, or a proc that
  # gets the turn's controller and the stream (text, usage: nil) and returns one.
  def answer(step, controller, stream)
    step = step.call(controller, stream) if step.respond_to?(:call)
    raise step if step.is_a?(Exception)

    step
  end

  def cancelled(controller) = Samagotchi::LLM::RequestCancelled.new(controller.reason)

  shared_examples "a too long request, trimmed and asked once more" do
    %i[turn_end payoff hard_edge].each do |rule|
      it "#{rule}: applies the waiting trims and asks the same step again, keeping the turn's work" do
        turn = attempt(start, [:read, :read, overflow, "Done."], strategy(rule))

        expect([turn.error, turn.result.text]).to eq([nil, "Done."])
        expect(turn.sent.map { |text| text.include?(stub_line) }).to eq([false, false, false, true])
        expect(rows(turn)).to eq(%w[overflow])
        expect(results(turn.result.conversation)).to eq(2)
        expect(turn.events.count { |event| event[:type] == :generation_started }).to eq(3)
      end
    end

    it "shows the ✂ row, then the retry with its reason, then the answer" do
      turn = attempt(start, [:read, :read, overflow, "Done."], strategy)

      expect(retries(turn)).to match([{ type: :generation_retrying, iteration: 3, restarted: true, reason: "context_overflow", status: 400,
                                        error_class: "Samagotchi::LLM::BadRequest", error_message: "main: HTTP 400: too long" }])
      types = turn.events.map { |event| event[:type] }
      at = types.index(:llm_context_edited)
      expect(types[at..]).to eq(%i[llm_context_edited generation_retrying context_status generation_chunk generation_completed])
    end

    it "raises the same error as today when nothing waits and the cut is off, with no row and no retry" do
      error = overflow
      turn = attempt(start, [:read, error, "never"], strategy(cut: :off))
      expect([turn.error, turn.sent.size, rows(turn), retries(turn)]).to match([equal(error), 2, [], []])

      turn = attempt(start, [:read, :read, error, "never"], strategy(layers: [], cut: :off))
      expect([turn.error, turn.sent.size, rows(turn), retries(turn)]).to match([equal(error), 3, [], []])
    end

    it "cuts when nothing waits (the default, no llm_context too): only the last step stays whole, and the turn goes on" do
      [strategy(layers: []), nil].each do |llm_context|
        turn = attempt(start, [:read, :read, overflow, "Done."], llm_context)

        expect([turn.error, turn.result.text, rows(turn), retries(turn).size]).to eq([nil, "Done.", %w[overflow], 1])
        expect(turn.sent.map { |text| text.scan("removed by chi to save space").size }).to eq([0, 0, 0, 1])
        expect(turn.sent.last.scan("200: line 200 of the cart").size).to eq(1)
        expect(turn.sent.last).to include("[CONTEXT: chi removed the text of 1 old tool outputs", "your last 1 steps are whole.]")
      end
    end

    it "fails as today when there is nothing to cut, or the host refuses the cut request too" do
      error = overflow
      turn = attempt(start, [:read, error, "never"], nil)
      expect([turn.error, turn.sent.size, rows(turn), retries(turn)]).to match([equal(error), 2, [], []])

      second = overflow("main: HTTP 400: still too long")
      turn = attempt(start, [:read, :read, overflow, second, "never"], nil)
      expect([turn.error, turn.sent.size, retries(turn).size]).to match([equal(second), 4, 1])
      expect(Samagotchi::LLM::FailedTurn.kept_steps(turn.error)).to be_nil
    end

    it "cuts nothing when a Stop came with the refusal" do
      stopped = lambda { |controller, _stream|
        controller.cancel!(:manual)
        overflow
      }
      turn = attempt(start, [:read, :read, stopped, "never"], nil)
      expect(turn.result).to be_canceled
      expect([turn.sent.size, rows(turn)]).to eq([3, []])
      expect(turn.result.conversation.none? { |entry| entry.key?(:edits) }).to be(true)
    end

    it "asks only once: a second overflow in the step ends the turn, whose work is rolled back" do
      second = overflow("main: HTTP 400: still too long")
      turn = attempt(start, [:read, :read, overflow, second, "never"], strategy)

      expect([turn.error, turn.sent.size, retries(turn).size]).to match([equal(second), 4, 1])
      expect(Samagotchi::LLM::FailedTurn.kept_steps(turn.error)).to be_nil
    end

    it "asks only once when more trims were staged while the retry ran" do
      staging = lambda { |_controller, _stream|
        entry = tool_host.llm_context_turn.conversation.find { |saved| Array(saved[:tool_ids]).include?("t2") }
        Samagotchi::LLMContextEdit.store(entry, Samagotchi::LLMContextEdit.new(id: "t2", kind: :stale, note: "old by now", by: "chi",
                                                                               staged_at: "2026-12-22T10:00:00Z", applied_at: nil))
        overflow("main: HTTP 400: still too long")
      }
      turn = attempt(start, [:read, :read, overflow, staging, "never"], strategy)

      expect([turn.error&.message, turn.sent.size, retries(turn).size]).to eq(["main: HTTP 400: still too long", 4, 1])
      waiting = tool_host.llm_context_turn.conversation.flat_map { |entry| (entry[:edits] || {}).values }.select { |edit| edit["applied_at"].nil? }
      expect(waiting.map { |edit| edit["note"] }).to eq(["old by now"])
    end

    it "asks again in a later step when new trims were staged since; with the cut off, only then" do
      turn = attempt(start, [:read, :read, overflow, :read, overflow, "Done."], strategy)
      expect([turn.error, rows(turn), retries(turn).map { |event| event[:iteration] }]).to eq([nil, %w[overflow overflow], [3, 4]])

      second = overflow
      turn = attempt(start, [:read, :read, overflow, :other, second, "never"], strategy(cut: :off))
      expect([turn.error, turn.sent.size, retries(turn).size]).to match([equal(second), 5, 1])
    end

    it "drops the text the refused request had streamed, from the answer and from what a Stop keeps" do
      half = lambda { |_controller, stream|
        stream.call("Half an")
        overflow
      }
      turn = attempt(start, [:read, :read, half, "Done."], strategy)
      expect([turn.result.text, turn.result.conversation.last[:content]]).to eq(["Done.", "Done."])

      stopped = lambda { |controller, stream|
        stream.call("The whole")
        controller.cancel!(:manual)
        cancelled(controller)
      }
      turn = attempt(start, [:read, :read, half, stopped], strategy)
      expect(turn.result).to be_canceled
      expect(turn.result.conversation.last[:content]).to eq("The whole\n[interrupted]")
      expect(rows(turn)).to eq(%w[overflow])
    end

    it "ends cancelled when a Stop came with the refusal: no second request, no trim applied" do
      stopped = lambda { |controller, _stream|
        controller.cancel!(:manual)
        overflow
      }
      turn = attempt(start, [:read, :read, stopped, "never"], strategy)

      expect(turn.result).to be_canceled
      expect([turn.sent.size, rows(turn), retries(turn)]).to eq([3, [], []])
      expect(turn.result.conversation.none? { |entry| entry.key?(:edits) }).to be(true)
    end

    it "ends cancelled when a Stop came with the second refusal" do
      stopped = lambda { |controller, _stream|
        controller.cancel!(:manual)
        overflow
      }
      turn = attempt(start, [:read, :read, overflow, stopped, "never"], strategy)

      expect(turn.error).to be_nil
      expect(turn.result).to be_canceled
      expect([turn.sent.size, rows(turn), retries(turn).size, results(turn.result.conversation)]).to eq([4, %w[overflow], 1, 2])
    end

    { "a plugin's cut" => Samagotchi::Cut.hook(by: "guard", reason: "loop"),
      "a steer" => Samagotchi::Cut.steer("chi_send") }.each do |name, cut|
      it "goes on as after any cut when #{name} came with the refusal, and applies no trim for it" do
        cut_short = lambda { |controller, stream|
          stream.call("Half an")
          controller.cancel_generation!(:hook, cut)
          queued << "look at this instead" if cut.steer
          overflow
        }
        turn = attempt(start, [:read, :read, cut_short, "Done."], strategy)

        expect([turn.error, turn.result.text, turn.result.canceled?]).to eq([nil, "Done.", false])
        expect([rows(turn), retries(turn)]).to eq([%w[turn_end], []])
        expect(turn.events.select { |event| event[:type] == :generation_completed }.map { |event| event[:finish_reason] }[2]).to eq("stopped")
      end

      it "goes on as after any cut when #{name} came with the second refusal" do
        cut_short = lambda { |controller, _stream|
          controller.cancel_generation!(:hook, cut)
          queued << "look at this instead" if cut.steer
          overflow
        }
        turn = attempt(start, [:read, :read, overflow, cut_short, "Done."], strategy)

        expect([turn.error, turn.result&.text, turn.sent.size]).to eq([nil, "Done.", 5])
        expect([rows(turn), retries(turn).size]).to eq([%w[overflow], 1])
      end
    end

    it "keeps the empty answer's retry temperature" do
      turn = attempt(start, [:read, :read, "", overflow, "Done."], strategy)

      expect(turn.result.text).to eq("Done.")
      expect(turn.temperatures).to eq([nil, nil, nil, 0.6, 0.6])
    end

    it "counts every request of the step in the error that ends it" do
      dropped = lambda { |_controller, stream|
        stream.call("Half")
        Samagotchi::LLM::RetryExhausted.new(attempts: 1, last_error: IOError.new("gone"), label: "main")
      }
      turn = attempt(start, [:read, :read, dropped, overflow, Samagotchi::LLM::ServerError.new("main: HTTP 503", host: "main", status: 503)],
                     strategy)

      expect(turn.error).to be_a(Samagotchi::LLM::ServerError)
      expect([turn.error.attempts, turn.sent.size]).to eq([3, 5])
    end

    it "leaves one [CONTEXT: …] line, over the budget at a turn's first request" do
      worked = attempt(start, [:read, :read, "Done."], nil).result.conversation
      turn = attempt([*worked, { role: "user", content: "go on" }], [overflow, "Done."],
                     strategy(layers: %i[stale forget], budget_tokens: 1_000))

      expect(turn.result.text).to eq("Done.")
      expect(turn.sent.map { |text| text.scan("[CONTEXT: ").size }).to eq([1, 1])
      expect(turn.sent.last).to include("superseded by a later read")
    end

    context "with a before_generation hook" do
      let(:kernel_hooks) { Samagotchi::Hooks::Registry.new }

      it "fires it once for the step" do
        fired = []
        kernel_hooks.register(:before_generation) { |event| fired << event[:iteration] }
        attempt(start, [:read, :read, overflow, "Done."], strategy)

        expect(fired).to eq([1, 2, 3])
      end
    end
  end

  # One run of +yield+ (controller, on_event), as "a too long request" reads it.
  def attempted
    turn = ran.new(events: [], sent: [], temperatures: [])
    @turn = turn
    turn.result = yield(Samagotchi::CancellationController.new.tap { |made| @controller = made }, ->(event) { turn.events << event })
    turn
  rescue Samagotchi::LLM::ProviderError => e
    turn.error = e
    turn
  end

  def drained = -> { queued.shift(queued.size) }

  describe "the native loop" do
    let(:steps) { [] }
    let(:tool_host) { kernel.tool_host }
    let(:kernel) do
      client = test_client
      allow(client).to receive(:complete) do |prompt, on_chunk: nil, sampling: nil, **|
        @turn.sent << prompt
        @turn.temperatures << sampling&.dig(:temperature)
        stream = lambda { |text, usage: nil|
          on_chunk&.call(content: text, payload: { "content" => text, "usage" => usage }.compact)
        }
        step = answer(steps.shift, @controller, stream)
        path = { read: file, other: other }[step]
        text = path ? "<tool_call>\n<function=read>\n<parameter=path>\n#{path}\n</parameter>\n</function>\n</tool_call>" : step
        stream.call(text)
        text
      end
      Samagotchi::KernelLoop.new(client: client, profile: Samagotchi::ModelProfile.qwen36, sleeper: ->(_seconds) {},
                                 services: Samagotchi::ToolHost::Services.none(hooks: kernel_hooks))
    end

    def attempt(messages, queue, llm_context)
      steps.replace(queue)
      attempted do |controller, on_event|
        kernel.run(messages, max_iterations: 10, context: under(llm_context), cancel_controller: controller,
                             pending_input: drained, on_stream_event: on_event)
      end
    end

    it_behaves_like "a too long request, trimmed and asked once more"
  end

  describe "the chat loop" do
    let(:steps) { [] }
    let(:adapter) do
      FakeChatAdapter.new(lambda { |on_delta:, **|
        stream = lambda { |text, reasoning: "", usage: nil|
          on_delta&.call(content: text, reasoning: reasoning, payload: { "usage" => usage }.compact)
        }
        step = answer(steps.shift, @controller, stream)
        next step unless step.is_a?(Symbol) || step.is_a?(String)

        path = { read: file, other: other }[step]
        path ? FakeChatAdapter.tools(["c#{@turn.sent.size}", "read", { "path" => path }]) : FakeChatAdapter.text(step)
      }).tap do |fake|
        allow(fake).to receive(:chat).and_wrap_original do |original, **request|
          @turn.sent << JSON.generate(request[:messages])
          @turn.temperatures << request[:options][:temperature]
          original.call(**request)
        end
      end
    end
    let(:tool_host) { test_tool_host(hooks: kernel_hooks) }
    let(:chat_loop) do
      test_chat_loop(tool_host, adapter: adapter, sleeper: ->(_seconds) {}).tap do |loop_|
        loop_.client = double("client", context_window: 100_000)
      end
    end

    def attempt(messages, queue, llm_context, **settings)
      steps.replace(queue)
      attempted do |controller, on_event|
        chat_loop.complete(messages: messages, model_name: "m", max_iterations: 10, context: under(llm_context, **settings),
                           cancel_controller: controller, pending_input: drained, on_stream_event: on_event)
      end
    end

    it_behaves_like "a too long request, trimmed and asked once more"

    it "forgets the counts the refused request streamed: the next estimate starts from the last answer's" do
      counted = lambda { |_controller, stream|
        stream.call("Half", usage: { "prompt_tokens" => 90_000, "completion_tokens" => 1 })
        overflow
      }
      turn = attempt(start, [:read, :read, counted, "Done."], strategy)

      used = turn.events.select { |event| event[:type] == :context_status }.map { |event| event[:usage][:estimated_used_tokens] }
      expect(used.size).to eq(4)
      expect(used.last).to be < used[2]
    end

    it "keeps none of the refused request's thinking when the retry is stopped" do
      refused = lambda { |_controller, stream|
        stream.call("", reasoning: "thought before the refusal")
        overflow
      }
      stopped = lambda { |controller, stream|
        stream.call("The whole", reasoning: "thought of the retry")
        controller.cancel!(:manual)
        cancelled(controller)
      }
      turn = attempt(start, [:read, :read, refused, stopped], strategy)

      expect(turn.result).to be_canceled
      expect(turn.result.conversation.filter_map { |entry| entry[:thinking] }).to eq(["thought of the retry"])
    end

    it "retries an overflow that came once the reasoning a host refused was left out, sending it again" do
      thinking = { role: "model", content: "Earlier.", thinking: "a long thought" }
      refused = Samagotchi::LLM::BadRequest.new("main: HTTP 400: unknown field reasoning_content", host: "main", status: 400,
                                                                                                    reasoning_refused: true)
      turn = attempt([start.first, { role: "user", content: "one" }, thinking, start.last],
                     [:read, :read, refused, overflow, "Done."], strategy, reasoning_history: :all)

      expect(turn.result.text).to eq("Done.")
      expect(turn.sent.map { |text| text.include?("a long thought") }).to eq([true, true, true, false, true])
      expect(turn.sent.last).to include(stub_line)
    end
  end

  # llama.cpp's words when the cells its slots share run out: every working
  # slot gets them, a small session because another one filled the pool.
  describe "llama.cpp's shared cells running out" do
    around { |example| FakeProviderServer.without_webmock { example.run } }

    let(:server) { FakeProviderServer.start }
    let(:cells) { { code: 500, message: "Context size has been exceeded.", type: "server_error" } }

    after { server.stop }

    def chat_answer
      server.enqueue("/v1/chat/completions", sse: "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Done.\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n")
      adapter = Samagotchi::LLM::OpenAIChat.new(base_url: server.base_url, host_name: "llama", env: {}, sleeper: ->(_seconds) {})
      test_chat_loop(adapter: adapter, sleeper: ->(_seconds) {})
        .complete(messages: start, model_name: "m", max_iterations: 2, context: under(strategy)).text
    end

    def native_answer
      server.enqueue("/completion", sse: "data: {\"content\":\"Done.\"}\n\ndata: {\"content\":\"\",\"stop\":true}\n\n")
      client = Samagotchi::Client.new(host: "127.0.0.1", port: server.port, name: "llama", env: {}, sleeper: ->(_seconds) {})
      Samagotchi::KernelLoop.new(client: client, profile: Samagotchi::ModelProfile.qwen36, sleeper: ->(_seconds) {})
                            .run(start, max_iterations: 2, context: under(strategy)).text
    end

    { "the chat loop" => ["/v1/chat/completions", :chat_answer], "the native loop" => ["/completion", :native_answer] }.each do |name, (path, ask)|
      it "is asked again by #{name} when it is a 500, and the turn completes" do
        server.enqueue(path, status: 500, json: { error: cells })

        expect(send(ask)).to eq("Done.")
        expect(server.requests.count { |request| request.path == path }).to eq(2)
      end

      it "is asked again by #{name} when it is a streamed error line, and the turn completes" do
        server.enqueue(path, sse: "error: #{JSON.generate(cells)}\n\n")

        expect(send(ask)).to eq("Done.")
        expect(server.requests.count { |request| request.path == path }).to eq(2)
      end
    end
  end

  describe "the chat loop on Anthropic's Messages" do
    around { |example| FakeProviderServer.without_webmock { example.run } }

    let(:server) { FakeProviderServer.start }

    after { server.stop }

    def refuse(message)
      server.enqueue("/v1/messages", status: 400, json: { type: "error", error: { type: "invalid_request_error", message: message } })
    end

    { "the waiting trims" => ["superseded by a later read", -> { strategy }], "chi's own cut" => ["removed by chi to save space", -> {}] }.each do |name, (words, rule)|
      it "recovers a thinking signature 400 on the retry, after #{name}" do
        call = lambda { |id, signature|
          [{ role: "model", content: "", thinking: "t", tool_calls: [{ id: id, name: "read", arguments: { "path" => file } }],
             anthropic_content: [{ "type" => "thinking", "thinking" => "t", "signature" => signature },
                                 { "type" => "tool_use", "id" => id, "name" => "read", "input" => { "path" => file } }] },
           { role: "tool_response", content: "[read]\n#{big}", tool_call_id: id, tool_ids: ["t#{id[1..]}"] }]
        }
        refuse("prompt is too long: 208310 tokens > 200000 maximum")
        server.enqueue("/v1/messages", status: 400,
                                       json: FakeProviderServer.fixture("claude_error_400_signature_system_changed.json", api: "anthropic"))
        server.enqueue("/v1/messages", sse: FakeProviderServer.fixture("claude_drop_block_input_transformations.sse", api: "anthropic"))
        adapter = Samagotchi::LLM::AnthropicMessages.new(base_url: server.root_url, host_name: "claude", env: {}, sleeper: ->(_seconds) {})
        events = []
        result = test_chat_loop(adapter: adapter)
                                          .complete(messages: [*start, *call.call("c1", "s1"), *call.call("c2", "s2")], reasoning_since: 1,
                                                    model_name: "claude-haiku-5-5", max_iterations: 1, context: under(instance_exec(&rule)),
                                                    on_stream_event: ->(event) { events << event })

        bodies = server.requests.select { |request| request.path == "/v1/messages" }.map(&:body)
        expect(bodies.map { |body| body.include?(words) }).to eq([false, true, true])
        expect(bodies.last).to include("drop_block")
        expect(events.count { |event| event[:type] == :generation_retrying }).to eq(1)
        expect(result).not_to be_canceled
      end
    end
  end
end
