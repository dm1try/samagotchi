# frozen_string_literal: true

require "tmpdir"
require "samagotchi/kernel_loop"
require "samagotchi/hooks"
require "samagotchi/llm/chat_loop"
require_relative "../support/fake_chat_adapter"
require_relative "../support/test_kernel"

# How each loop wraps a single tool call: the text the model gets back, the
# tool_call_started/completed events, the before/after hooks, the veto and
# the output cap. Both loops run a REAL KernelLoop dispatch (not a fake
# kernel), so wrapping bugs show up. Native is the reference; the chat loop
# expectations document where it differs from native.
RSpec.describe "Tool call wrapper parity" do
  let(:dir) { Dir.mktmpdir("wrapper-parity") }
  let(:file) { File.join(dir, "notes.txt").tap { |p| File.write(p, "hello from the file\n") } }
  let(:hooks) { Samagotchi::Hooks::Registry.new }
  let(:fired) { [] }
  let(:events) { [] }
  let(:on_event) { ->(e) { events << e } }

  before do
    hooks.register(:before_tool_call) { |e| fired << [:before_tool_call, e[:params]] }
    hooks.register(:after_tool_call) { |e| fired << [:after_tool_call, e[:output]] }
  end

  after { FileUtils.rm_rf(dir) }

  def started = events.find { |e| e[:type] == :tool_call_started }
  def completed = events.find { |e| e[:type] == :tool_call_completed }

  # ── Native (raw-prompt KernelLoop) ────────────────────────────────────────

  def run_native(max_tool_output_chars: nil, prompts: [], call: %(call:read{path: "#{file}"}), session_dir: nil, window: nil)
    client = double("client", context_window: window)
    replies = [%(<|tool_call>#{call}<tool_call|>), "done"]
    allow(client).to receive(:complete) do |prompt, *|
      prompts << prompt
      replies.shift
    end
    kernel = Samagotchi::KernelLoop.new(client: client, profile: "gemma4", services: Samagotchi::ToolHost::Services.none(hooks: hooks))
    context = run_context(tools: kernel.tool_host.tools, settings: kernel.tool_host.turn_settings, session_dir: session_dir)
    result = kernel.run([{ role: "user", content: "read it" }], on_stream_event: on_event,
                        max_tool_output_chars: max_tool_output_chars, context: context)
    tool_response = result.conversation.find { |m| m[:role] == "tool_response" }
    [result, tool_response[:content]]
  end

  # ── Chat loop ─────────────────────────────────────────────────────────────

  def run_chat(max_tool_output_chars: nil, call: ["c1", "read", { "path" => file }], session_dir: nil, window: nil,
               adapter_class: FakeChatAdapter)
    kernel = Samagotchi::KernelLoop.new(client: double("client", context_window: nil), profile: "gemma4", services: Samagotchi::ToolHost::Services.none(hooks: hooks))
    context = run_context(tools: kernel.tool_host.tools, settings: kernel.tool_host.turn_settings, session_dir: session_dir)
    adapter = adapter_class.new(FakeChatAdapter.tools(call), FakeChatAdapter.text("done"))
    backend = Samagotchi::LLM::ChatLoop.new(kernel: kernel, adapter: adapter)
    # The host's client (the Engine sets it with the adapter): its window, for the guard.
    backend.client = double("client", context_window: window)
    result = backend.complete(messages: [{ role: "user", content: "read it" }], on_stream_event: on_event,
                              max_tool_output_chars: max_tool_output_chars, context: context)
    tool_response = result.conversation.find { |m| m[:role] == "tool_response" }
    [result, tool_response[:content]]
  end

  describe "a normal call" do
    it "native: the model gets one [read] prefix; params, hooks and activity are filled" do
      result, seen = run_native
      expect(seen).to start_with("[read]\n")
      expect(seen).not_to include("[read]\n[read]")
      expect(seen).to include("hello from the file")
      expect(started[:params]).to start_with(%(path="#{dir[0, 20]}))
      expect(completed[:output]).to eq(seen)
      expect(completed[:activity]).to include(tool: "read", status: "ok")
      expect(fired.map(&:first)).to eq(%i[before_tool_call after_tool_call])
      expect(result.tool_activity).to eq([completed[:activity]])
    end

    it "chat: the same params, hooks and tool_activity" do
      result, seen = run_chat
      expect(seen).to start_with("[read]\n")
      expect(seen).not_to include("[read]\n[read]")
      expect(seen).to include("hello from the file")
      expect(started[:params]).to start_with(%(path="#{dir[0, 20]}))
      expect(completed[:output]).to eq(seen)
      expect(completed[:activity]).to include(tool: "read", status: "ok")
      expect(fired.map(&:first)).to eq(%i[before_tool_call after_tool_call])
      expect(fired.first.last).to start_with(%(path="#{dir[0, 20]}))
      expect(result.tool_activity).to eq([completed[:activity]])
    end
  end

  describe "a vetoed call" do
    before { hooks.register(:before_tool_call) { |e| e[:blocked] = true; e[:block_reason] = "nope" } }

    it "native: one [read] prefix on the veto text, status blocked, after_tool_call still fires" do
      _result, seen = run_native
      expect(seen).to eq("[read] Error: blocked by guardrail: nope")
      expect(completed[:activity]).to include(tool: "read", status: "blocked")
      expect(fired.map(&:first)).to eq(%i[before_tool_call after_tool_call])
    end

    it "chat: the same veto text" do
      _result, seen = run_chat
      expect(seen).to eq("[read] Error: blocked by guardrail: nope")
      expect(completed[:activity]).to include(tool: "read", status: "blocked")
      expect(fired.map(&:first)).to eq(%i[before_tool_call after_tool_call])
    end
  end

  describe "a raising tool" do
    before { allow(Samagotchi::Tools::Read).to receive(:call).and_raise(RuntimeError, "boom") }

    it "native: dispatch turns it into a prefixed error" do
      _result, seen = run_native
      expect(seen).to eq("[read] Error: boom")
      expect(completed[:activity]).to include(tool: "read", status: "error")
    end

    it "chat: the same prefixed error" do
      _result, seen = run_chat
      expect(seen).to eq("[read] Error: boom")
      expect(completed[:activity]).to include(tool: "read", status: "error")
    end
  end

  describe "output over the cap" do
    it "native: the model gets the capped output, as the event and the hook do" do
      prompts = []
      _result, seen = run_native(max_tool_output_chars: 10, prompts: prompts)
      expect(completed[:output]).to match(/\A\[read\]\nhel\n\[cut: 10 of \d+ chars; read it in parts\]\z/)
      expect(completed[:output_truncated]).to be(true)
      expect(seen).to eq(completed[:output])
      expect(prompts.last).not_to include("hello from the file")
      expect(fired.last).to eq([:after_tool_call, completed[:output]])
    end

    it "both loops take the cap from config when no override is given" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("max_tool_output_chars").and_return(12)
      run_native
      native_cut = completed[:output][/\[cut: \d+/]
      events.clear
      run_chat
      expect([native_cut, completed[:output][/\[cut: \d+/]]).to eq(["[cut: 12", "[cut: 12"])
    end

    it "chat: the model gets the capped output too" do
      _result, seen = run_chat(max_tool_output_chars: 10)
      expect(completed[:output]).to match(/\A\[read\]\nhel\n\[cut: 10 of \d+ chars; read it in parts\]\z/)
      expect(completed[:output_truncated]).to be(true)
      expect(seen).to eq(completed[:output])
      expect(fired.last).to eq([:after_tool_call, completed[:output]])
    end

    it "an execute result: both loops give the model the same head, tail and saved file" do
      long = "stdout:\n#{(1..500).map { |i| "line #{i}" }.join("\n")}\n9 examples, 0 failures\nexit: 0"
      allow(Samagotchi::Tools::Execute).to receive(:call).and_return(long)
      session = dir
      _result, native = run_native(max_tool_output_chars: 2000, call: %(call:execute{command: "rspec"}), session_dir: session)
      events.clear
      _result, chat = run_chat(max_tool_output_chars: 2000, call: ["c1", "execute", { "command" => "rspec" }],
                               session_dir: session)

      expect(chat).to eq(native)
      expect(native).to end_with("9 examples, 0 failures\nexit: 0")
      expect(native).to include("the whole output is saved in #{dir}/tool_output/execute-")
      expect(completed[:output]).to eq(chat)
    end

    it "a task_wait result: both loops name the task's log in the gap line" do
      long = "task_id: t1\noutput_path: /tasks/t1.log\noutput_tail:\n#{(1..500).map { |i| "line #{i}" }.join("\n")}"
      allow(Samagotchi::Tools::TaskWait).to receive(:call).and_return(Samagotchi::Tools::RefText.new(long, "/tasks/t1.log"))
      _result, native = run_native(max_tool_output_chars: 2000, call: %(call:task_wait{task_id: "t1"}))
      events.clear
      _result, chat = run_chat(max_tool_output_chars: 2000, call: ["c1", "task_wait", { "task_id" => "t1" }])

      expect(chat).to eq(native)
      expect(native).to end_with("line 500")
      expect(native).to include("the task's whole output is in /tasks/t1.log")
    end
  end

  describe "a memory_read result over max_tool_output_chars" do
    let(:long) { (1..600).map { |i| "memory line #{i}" }.join("\n") }
    let(:native_call) { %(call:memory_read{name: "big", scope: "system"}) }
    let(:chat_call) { ["c1", "memory_read", { "name" => "big", "scope" => "system" }] }

    around { |ex| with_config_home(File.join(dir, "config")) { ex.run } }

    before { allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return(long) }

    it "both loops give the model all of it, not cut by max_tool_output_chars" do
      _result, native = run_native(max_tool_output_chars: 2000, call: native_call)
      expect(completed[:output_truncated]).to be(false)
      events.clear
      _result, chat = run_chat(max_tool_output_chars: 2000, call: chat_call)

      expect(chat).to eq(native)
      expect(native).to end_with("memory line 600")
      expect(native).not_to include("[cut:")
      expect(completed[:output_truncated]).to be(false)
    end

    it "both loops cut it alike at memory.read_max_chars, with the line naming the memory file" do
      with_env("SAMAGOTCHI_MEMORY_READ_MAX_CHARS" => "1500") do
        _result, native = run_native(max_tool_output_chars: 2000, call: native_call)
        events.clear
        _result, chat = run_chat(max_tool_output_chars: 2000, call: chat_call)

        expect(chat).to eq(native)
        expect(native.length).to be <= 1500
        expect(native).to match(/\[cut: \d+ of \d+ chars; the rest is in the memory's \.md file in .+: read it with start_line\]\z/)
        expect(completed[:output_truncated]).to be(true)
      end
    end

    describe "the overflow guard (a result over half the window, with no memory.read_max_chars)" do
      # A 1000-token window at 4 chars a token: a result over 2000 chars is cut.
      let(:guard_line) { /\[cut: \d+ of \d+ chars; the rest is in the memory's \.md file in .+: read it with start_line\]\z/ }
      # A remote host: the chat loop's window comes from its adapter, not the host's client.
      let(:listed_adapter) do
        Class.new(FakeChatAdapter) do
          def remote? = true
          def context_window(model: nil) = 1000
        end
      end

      it "native: cuts it on a known window" do
        _result, seen = run_native(max_tool_output_chars: 20_000, call: native_call, window: 1000)
        expect(seen).to match(guard_line)
        expect(seen.length).to be <= 2000
        expect(completed[:output_truncated]).to be(true)
      end

      it "chat: cuts it alike on a known window of the host's client" do
        _result, native = run_native(max_tool_output_chars: 20_000, call: native_call, window: 1000)
        events.clear
        _result, chat = run_chat(max_tool_output_chars: 20_000, call: chat_call, window: 1000)
        expect(chat).to eq(native)
      end

      it "chat: cuts it on a window only the adapter's model list knows" do
        _result, seen = run_chat(max_tool_output_chars: 20_000, call: chat_call, adapter_class: listed_adapter)
        expect(seen).to match(guard_line)
        expect(seen.length).to be <= 2000
      end

      it "neither loop guards an unknown window" do
        _result, native = run_native(max_tool_output_chars: 20_000, call: native_call)
        events.clear
        _result, chat = run_chat(max_tool_output_chars: 20_000, call: chat_call)
        expect(chat).to eq(native)
        expect(native).to end_with("memory line 600")
        expect(native).not_to include("[cut:")
      end

      it "a set memory.read_max_chars wins over the guard" do
        with_env("SAMAGOTCHI_MEMORY_READ_MAX_CHARS" => "5000") do
          _result, seen = run_native(max_tool_output_chars: 20_000, call: native_call, window: 1000)
          expect(seen.length).to be_between(4000, 5000)
        end
      end
    end
  end
end
