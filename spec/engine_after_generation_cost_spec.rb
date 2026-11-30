# frozen_string_literal: true

require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/client"
require "samagotchi/kernel_loop"
require "samagotchi/llm/chat_loop"
require "samagotchi/llm/openai_chat"
require "samagotchi/plugin/context"
require "samagotchi/session_chips"
require "tmpdir"
require "fileutils"
require_relative "support/fake_provider_server"
require "support/test_kernel"

# ctx.cost read in an :after_generation handler already counts that
# generation's spend, on both paths: SessionMetrics closes the generation at
# its :generation_completed, emitted before the hook fires. cost-cap's chip
# (ctx.chips, docs/plugins.md) is set there, once per generation.
RSpec.describe Samagotchi::Engine, "ctx.cost at :after_generation" do
  around do |example|
    original = ENV["SAMAGOTCHI_DEFAULT_MODEL"]
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Qwen3.6"
    FakeProviderServer.without_webmock { example.run }
  ensure
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = original
  end

  let(:server) { FakeProviderServer.start }
  let(:client) { Samagotchi::Client.new(host: "127.0.0.1", port: server.port, sleeper: ->(_s) {}) }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "Qwen3.6", working_directory: Dir.pwd) }
  let(:ctx) { Samagotchi::Plugin::Context.new(bundle: "b", label: "l", settings: {}, host: engine.send(:plugin_host)) }
  let(:seen) { [] }

  before { allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("") }
  after { server.stop }

  def run_turn
    engine.register_hook(:after_generation) { |_event| seen << ctx.cost.total }
    engine.run_turn(session, "hi", on_event: ->(_e) {})
  end

  describe "on the chat path" do
    let(:kernel) { test_kernel(client: client) }
    let(:engine) { described_class.new(client: client, kernel: kernel, profile: "qwen36") }
    let(:adapter) { Samagotchi::LLM::OpenAIChat.new(base_url: server.base_url, host_name: "box", sleeper: ->(_s) {}) }

    before do
      allow(kernel).to receive(:strip_model_thought) { |text| text.to_s.strip }
      allow(engine).to receive(:backend_for).and_return(Samagotchi::LLM::ChatLoop.new(kernel: kernel, adapter: adapter))
    end

    def delta(fields = {}, finish: nil)
      "data: #{JSON.generate(choices: [{ index: 0, delta: fields, finish_reason: finish }])}\n\n"
    end

    # The owner's cost rule for cost-cap's chip: one write and one
    # :chips_updated per generation, however many chunks it streamed.
    it "lets a chip set at :after_generation write once for a generation of many chunks" do
      state_dir = Dir.mktmpdir("cost-chip-")
      engine.session_state_dir = state_dir
      announced = []
      engine.subscribe(observer: ->(event) { announced << event if event[:type] == :chips_updated })
      engine.register_hook(:after_generation) { |_event| ctx.chips.set("cap", label: "cap · $#{format("%.2f", ctx.cost.total)} of $5.00") }
      usage = { prompt_tokens: 100, completion_tokens: 40, cost: 0.25 }
      chunks = Array.new(40) { |i| delta({ content: "word#{i} " }) }
      server.enqueue("/v1/chat/completions", sse: [*chunks, delta({}, finish: "stop"),
                                                   "data: #{JSON.generate(choices: [], usage: usage)}\n\n", "data: [DONE]\n\n"])

      engine.run_turn(session, "hi", on_event: ->(_e) {})

      expect(announced.size).to eq(1)
      expect(Samagotchi::SessionChips.read(session.id, state_dir: state_dir).dig("b", "cap", "label")).to eq("cap · $0.25 of $5.00")
    ensure
      FileUtils.rm_rf(state_dir)
    end

    it "includes the generation's reported cost" do
      usage = { prompt_tokens: 100, completion_tokens: 5, cost: 0.25 }
      server.enqueue("/v1/chat/completions", sse: [delta({ content: "PONG" }), delta({}, finish: "stop"),
                                                   "data: #{JSON.generate(choices: [], usage: usage)}\n\n",
                                                   "data: [DONE]\n\n"])

      run_turn

      expect(seen).to eq([0.25])
    end
  end

  describe "on the native path" do
    let(:kernel) { Samagotchi::KernelLoop.new(client: client, profile: Samagotchi::ModelProfile.qwen36) }
    let(:engine) { described_class.new(client: client, kernel: kernel, profile: "qwen36") }

    def event(fields) = "data: #{JSON.generate(fields)}\n\n"

    it "includes the generation's reported cost" do
      server.enqueue("/completion", sse: [event(content: "PONG"),
                                          event(content: "", stop: true,
                                                usage: { prompt_tokens: 100, completion_tokens: 5, cost: 0.5 })])

      run_turn

      expect(seen).to eq([0.5])
    end
  end
end
