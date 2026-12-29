# frozen_string_literal: true

require "samagotchi/engine"
require "samagotchi/kernel_loop"
require "samagotchi/terminal_ui"
require "samagotchi/hooks"
require "support/fake_chat_adapter"
require "support/test_kernel"

RSpec.describe "TUI hooks forwarding regression" do
  # Repro for the bug where TerminalUI created a KernelLoop without hooks
  # and Engine failed to propagate its registry, leaving
  # before_generation/after_generation/before_tool_call/after_tool_call dead
  # in interactive (TUI) mode. The TUI's Engine builds the kernel now; a
  # kernel handed to an Engine still gets its registry.

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  let(:client) { test_client }

  describe "Engine owns hooks, KernelLoop reuses them" do
    it "propagates Engine registry to an externally-supplied KernelLoop" do
      external_kernel = Samagotchi::KernelLoop.new(client: client)
      expect(external_kernel.tool_host.hooks).to be_nil

      engine = Samagotchi::Engine.new(client: client, kernel: external_kernel)

      engine_hooks = engine.hooks
      expect(engine_hooks).to be_a(Samagotchi::Hooks::Registry)
      expect(external_kernel.tool_host.hooks).to be(engine_hooks)
      expect(external_kernel.tool_host.hooks).not_to be_nil
    end

    it "hands its own reminder store and tools to an externally-supplied KernelLoop" do
      external_kernel = Samagotchi::KernelLoop.new(client: client, services: Samagotchi::ToolHost::Services.none(reminder_store: Samagotchi::ReminderStore.new))

      engine = Samagotchi::Engine.new(client: client, kernel: external_kernel)

      expect(external_kernel.tool_host.reminder_store).to be(engine.reminder_store)
      expect(external_kernel.tool_host.tools).to be(engine.tools)
    end

    it "hands an externally-supplied KernelLoop all its services at once, as it builds its own with" do
      external_kernel = Samagotchi::KernelLoop.new(client: client)

      engine = Samagotchi::Engine.new(client: client, kernel: external_kernel, muted_memories: ["gh-helper"])

      services = external_kernel.tool_host.services
      expect(services).to be_frozen
      expect(services.gate).to be_a(Samagotchi::Guardrails::Gate)
      expect(services.peers).to be_a(Samagotchi::Engine::PeerView).and(have_attributes(engine: engine))
      expect(services.warmup).to be_a(Samagotchi::PromptWarmup)
      expect(services.question_handler).to respond_to(:call)
      expect(services.generation_guard).to respond_to(:call)
      expect(services.muted_memory_names.to_a).to eq(engine.muted_memory_names)
    end

    it "shares the same registry instance so Engine#register_hook is visible to KernelLoop" do
      external_kernel = Samagotchi::KernelLoop.new(client: client)
      engine = Samagotchi::Engine.new(client: client, kernel: external_kernel)

      fired = []
      engine.register_hook(:before_generation) { |ev| fired << ev[:type] }

      # KernelLoop should fire the same registry entry
      external_kernel.tool_host.hooks.fire(:before_generation, { type: :before_generation })
      expect(fired).to eq([:before_generation])
    end
  end

  describe "TerminalUI (TUI) integration path" do
    it "its Engine uses the chat backend when the model's host speaks api: openai" do
      registry = Samagotchi::HostRegistry.new(hosts_config: { "oai" => { host: "oai.test", port: 8000, api: :openai } })
      tui = Samagotchi::TerminalUI.new(client: client, host_registry: registry, model_name: "oai:m")

      expect(tui.engine.backend).to be_a(Samagotchi::LLM::ChatLoop)
    end

    it "TerminalUI's Engine and KernelLoop share the same hooks registry" do
      allow(client).to receive(:complete).and_return("hello")
      tui = Samagotchi::TerminalUI.new(client: client)

      engine = tui.engine
      kernel = tui.engine.instance_variable_get(:@kernel)

      engine_hooks = engine.hooks
      expect(engine_hooks).to be_a(Samagotchi::Hooks::Registry)
      expect(kernel.tool_host.hooks).to be(engine_hooks)
    end

    it "hook registered via Engine fires during a ChatLoop run driven directly (not Engine#run_turn)" do
      # A single generation with no tool calls, so the loop completes in 1 iteration
      registry = chat_registry(FakeChatAdapter.new(FakeChatAdapter.text("hi from model")))

      tui = Samagotchi::TerminalUI.new(client: client, host_registry: registry)
      engine = tui.engine

      gen_fired = []
      tool_fired = []
      engine.register_hook(:before_generation) { |ev| gen_fired << ev[:type] }
      engine.register_hook(:before_tool_call) { |ev| tool_fired << ev[:type] }

      # The loop driven directly, not via Engine#run_turn: its tool host's
      # hooks are the Engine's, so its own hooks fire.
      result = engine.backend.complete(messages: [{ role: "system", content: "sys" }, { role: "user", content: "hi" }], model_name: "m")
      expect(result).to be_a(Samagotchi::LLM::ModelResult)
      expect(gen_fired).to include(:before_generation)

      # Also verify that mutating hooks via Engine is reflected live in the tool host
      expect(engine_tool_host(engine).hooks).to be(engine.hooks)
      expect(tool_fired).to be_empty # no tools in this stub, but at least no error
    end
  end
end
