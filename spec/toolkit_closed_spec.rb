# frozen_string_literal: true

require "tmpdir"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/toolkit"
require "samagotchi/tools/builtins"
require "samagotchi/tools/registry"
require "samagotchi/tools/tool_index"
require "samagotchi/tools/tool_surface"
require "samagotchi/system_prompt"
require "samagotchi/tool_runner"
require "support/thinking_off"
require "support/test_kernel"

# A closed kit (a config kit whose `tools:` is the list, rules 1–6): what
# the Registry, the surface and the prompt do with one — built-ins stay
# open, a strict closed kit leaves no prompt line and never reaches the
# guardrail gate, and a kit that lists call_tool gets the open behaviour
# with its named tools alone.
RSpec.describe "closed toolkits" do
  include_context "thinking off"

  let(:client) { test_client }
  let(:kernel) { test_kernel(client: client) }
  let(:events) { [] }
  let(:contexts) { [] }

  let(:result) do
    Samagotchi::LLM::ModelResult.new(text: "ok",
                                     conversation: [{ role: "user", content: "hi" }, { role: "model", content: "ok" }],
                                     exhausted: false, pending_tool_calls: false, tool_activity: [])
  end

  let(:config) do
    { "nano" => { "tools" => %w[execute task_wait] },
      "nano-lazy" => { "tools" => %w[execute task_wait find_tools call_tool] } }
  end

  around do |example|
    original = ENV["SAMAGOTCHI_DEFAULT_MODEL"]
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Gemma-4B-it"
    example.run
  ensure
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = original
  end

  before do
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    allow(Samagotchi::Toolkit).to receive(:config_kits) { config }
    allow(kernel).to receive(:run) do |_messages, context:, **|
      contexts << context
      result
    end
  end

  def engine = @engine ||= Samagotchi::Engine.new(client: client, kernel: kernel, profile: "gemma4")

  def session(toolkit = nil)
    Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: Dir.pwd).tap do |s|
      s.toolkit = toolkit
    end
  end

  def turn(sess) = engine.run_turn(sess, "hi", on_event: ->(event) { events << event })

  def surface = contexts.last.surface

  describe "a strict closed kit" do
    it "declares exactly its list, no index tools, and prompts it with no not-loaded line" do
      turn(session(Samagotchi::Toolkit.new(name: "nano")))

      expect(surface.declared_names).to eq(%w[execute task_wait])
      expect(surface.left_out.values).to all(eq(:outside))
      expect(surface.index_only).to be_empty
      expect(engine.system_prompt).not_to include("Not loaded in this session")
      expect(engine.system_prompt).not_to include("Not declared in this session")
    end

    it "declares exactly execute, task_wait and forget_outputs under the forget layer" do
      sess = session(Samagotchi::Toolkit.new(name: "nano"))
      sess.llm_context = Samagotchi::LLMContextOverride.new(strategy: %i[forget])
      turn(sess)

      expect(surface.declared_names).to eq(%w[execute task_wait forget_outputs])
      expect(surface.index_only).to be_empty
      expect(surface.left_out.keys).not_to include("forget_outputs")
    end

    it "keeps its declared names and prompt unchanged when a plugin tool registers mid-session" do
      sess = session(Samagotchi::Toolkit.new(name: "nano"))
      turn(sess)
      prompt_before = engine.system_prompt

      engine.tools.register("plain", schema: { name: "plain" }, handler: ->(*) {}, source: "spec")
      engine.tools.register("always", schema: { name: "always" }, handler: ->(*) {}, source: "spec", declare: :always)
      turn(sess)

      expect(surface.declared_names).to eq(%w[execute task_wait])
      expect(engine.system_prompt).to eq(prompt_before)
    end

    it "declares an :always tool when listed, ignoring one it doesn't list" do
      allow(Samagotchi::Toolkit).to receive(:config_kits).and_return({ "nano-always" => { "tools" => %w[execute knowledge_search] } })
      engine
      engine.tools.register("knowledge_search", schema: { name: "knowledge_search" }, handler: ->(*) {}, source: "k",
                            declare: :always)
      engine.tools.register("plain", schema: { name: "plain" }, handler: ->(*) {}, source: "spec")

      sess = session(Samagotchi::Toolkit.new(name: "nano-always"))
      turn(sess)

      expect(surface.declared_names).to include("execute", "knowledge_search")
      expect(surface.left_out.keys).to include("plain")
    end

    it "gives the no-such-tool answer to a direct call of an undeclared tool" do
      outputs = []
      allow(kernel).to receive(:run) do |_messages, context:, **|
        turn_outputs = ["write"].map { |name| kernel.tool_host.dispatch_tool_call({ name: name, args: {} }, context)[:output] }
        outputs << turn_outputs
        result
      end
      turn(session(Samagotchi::Toolkit.new(name: "nano")))

      expect(outputs.first.first).to eq("Error: no such tool. Available: execute, task_wait")
    end

    it "adds only the session's own add tool (/toolkit add read)" do
      sess = session(Samagotchi::Toolkit.new(name: "nano"))
      sess.toolkit = sess.toolkit.adding("read")
      turn(sess)

      expect(surface.declared_names).to eq(%w[execute read task_wait])
    end

    it "makes it lazy with /toolkit add call_tool, strict again with /toolkit remove call_tool" do
      sess = session(Samagotchi::Toolkit.new(name: "nano"))
      sess.toolkit = sess.toolkit.adding("call_tool")
      turn(sess)
      expect(surface.declared_names).to include("find_tools", "call_tool")

      sess.toolkit = sess.toolkit.removing("call_tool")
      contexts.clear
      turn(sess)
      expect(surface.declared_names).not_to include("find_tools", "call_tool")
      expect(surface.index_only).to be_empty
    end

    it "warns once at worker start for a name in tools: that no registered tool has" do
      allow(Samagotchi::Toolkit).to receive(:config_kits).and_return({ "nano" => { "tools" => %w[execute bogus_tool] } })
      turn(session(Samagotchi::Toolkit.new(name: "nano")))

      lines = events.select { |e| e[:type] == :guardrail_warning }.map { |e| e[:message] }
      expect(lines).to include("toolkit.kits.nano: tools names no tool bogus_tool")
    end

    it "warns about, and ignores, find_tools listed without call_tool" do
      allow(Samagotchi::Toolkit).to receive(:config_kits).and_return({ "nano" => { "tools" => %w[execute find_tools] } })
      turn(session(Samagotchi::Toolkit.new(name: "nano")))

      lines = events.select { |e| e[:type] == :guardrail_warning }.map { |e| e[:message] }
      expect(lines).to include("toolkit.kits.nano: find_tools is ignored without call_tool")
      expect(surface.declared_names).to eq(%w[execute])
    end
  end

  describe "a kit that lists call_tool (nano-lazy)" do
    it "declares its list plus find_tools and call_tool" do
      turn(session(Samagotchi::Toolkit.new(name: "nano-lazy")))

      expect(surface.declared_names).to eq(%w[execute task_wait call_tool find_tools])
    end

    it "lists the undeclared tools in the not-loaded line" do
      turn(session(Samagotchi::Toolkit.new(name: "nano-lazy")))

      prompt = engine.system_prompt
      expect(prompt).to include("Not declared in this session (toolkit nano-lazy): ")
      line = prompt[/Not declared in this session \(toolkit nano-lazy\): [^\n]*/]
      expect(line).to include("read")
      expect(line).to include("write")
    end

    it "makes a kit on it strict again when call_tool is removed" do
      sess = session(Samagotchi::Toolkit.new(name: "nano-lazy"))
      sess.toolkit = sess.toolkit.removing("call_tool")
      turn(sess)

      expect(surface.declared_names).not_to include("find_tools", "call_tool")
      expect(surface.index_only).to be_empty
    end
  end

  describe "call_tool through a strict closed kit's call" do
    it "runs the tool the call names (chi/read) via the unwrap" do
      sess = session(Samagotchi::Toolkit.new(name: "nano-lazy"))
      turn(sess)
      context = run_context(tools: kernel.tool_host.tools)

      Dir.mktmpdir do |tmp|
        file = File.join(tmp, "a.txt")
        File.write(file, "hello nano-lazy\n")
        runner = Samagotchi::ToolRunner.new(kernel.tool_host)
        call = { name: "call_tool", args: { "tool" => "chi/read", "args" => { "path" => file } } }
        result = runner.run(call, context: context, iteration: 1, call_index: 1, call_count: 1, on_stream_event: nil,
                            max_tool_output_chars: nil)

        expect(result.output).to include("hello nano-lazy")
      end
    end
  end

  describe "groups are reached, and a chrome group reaches only chrome" do
    it "declares find_tools/call_tool, reaching only the chrome group" do
      kits = Samagotchi::Toolkit.kits(config: { "browse" => { "tools" => ["execute"], "groups" => ["chrome"] } })
      resolved = Samagotchi::Toolkit.new(name: "browse").resolve(kits)

      registry = Samagotchi::Tools::Builtins.registry
      index = Samagotchi::Tools::ToolIndex.new
      source = index.source(label: "mcp", prefix: "mcp_", context: Object.new,
                            acts_as: ->(group, name) { "mcp_#{group}_#{name}" }, call: ->(*) { "ran" })
      index.add(source)
      source.publish([Samagotchi::Tools::ToolIndex::Group.new(
        name: "chrome", summary: "browser",
        tools: [Samagotchi::Tools::ToolIndex::Tool.new(group: "chrome", name: "new_page",
                                                       acts_as: "mcp_chrome_new_page",
                                                       schema: { "type" => "object" })]
      )])
      index.declare(registry)
      registry.toolkit = resolved
      surface = Samagotchi::Tools::ToolSurface.for(registry)

      expect(surface.declared_names).to include("find_tools", "call_tool")
      expect(index.reached_groups(surface).map(&:name)).to eq(["chrome"])
      expect(registry.reachable_names).to be_empty
      expect(surface.left_out.values).to all(eq(:outside))
    end
  end

  describe "worker-start warnings" do
    it "warns for a tool no tool has, once, through a real turn" do
      allow(Samagotchi::Toolkit).to receive(:config_kits).and_return({ "nano" => { "tools" => %w[execute exceute] } })
      sess = session(Samagotchi::Toolkit.new(name: "nano"))
      turn(sess)
      turn(sess)

      lines = events.select { |e| e[:type] == :guardrail_warning }.map { |e| e[:message] }
      expect(lines.tally).to include("toolkit.kits.nano: tools names no tool exceute" => 1)
    end

    it "warns for nothing on a nano-lazy kit (find_tools and call_tool are index tools)" do
      sess = session(Samagotchi::Toolkit.new(name: "nano-lazy"))
      turn(sess)

      lines = events.select { |e| e[:type] == :guardrail_warning }.map { |e| e[:message] }
      expect(lines).to be_empty
    end
  end

  describe "an ask rule on a tool outside a strict closed kit" do
    it "fires no before_tool_call, shows no card and answers the no-such-tool error" do
      registry = Samagotchi::Tools::Builtins.registry
      index = Samagotchi::Tools::ToolIndex.new
      index.declare(registry)
      registry.toolkit = Samagotchi::Toolkit.new(name: "nano").resolve(Samagotchi::Toolkit.kits(
        config: { "nano" => { "tools" => %w[execute task_wait] } }
      ))
      hooks = Samagotchi::Hooks::Registry.new
      kernel = test_kernel(client: client, hooks: hooks, tools: registry)
      runner = Samagotchi::ToolRunner.new(kernel.tool_host)
      context = run_context(tools: registry)

      asked = false
      hooks.register(:before_tool_call) { |event| event[:guardrail].ask!("sure?", rule: "write-ask", source: "config") }
      hooks.register(:before_tool_call) { |_event| asked = true }

      result = runner.run({ name: "write", content: "x" }, context: context, iteration: 1, call_index: 1, call_count: 1,
                            on_stream_event: nil, max_tool_output_chars: nil)

      expect(result.output).to include("Error: no such tool. Available: execute, task_wait")
      expect(asked).to be(false)
    end
  end
end
