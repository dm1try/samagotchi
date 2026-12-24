# frozen_string_literal: true

require "tmpdir"
require "samagotchi/tool_runner"
require "samagotchi/llm/openai_chat"
require "samagotchi/hooks"
require "samagotchi/kernel_loop"
require "samagotchi/guardrails"
require "samagotchi/tools/builtins"
require "samagotchi/tools/builtin_calls"
require "samagotchi/tools/tool_index"
require "samagotchi/toolkit"
require "samagotchi/plugin/tool_spec"
require "support/test_kernel"

# A call_tool of one of chi's own tools runs as that tool (lean tools P2b):
# ToolIndex#unwrap is ToolRunner#run's first step, so the gate, the hooks,
# the approvals and the row see the real call, with via: "call_tool".
RSpec.describe "call_tool on a built-in" do
  let(:hooks) { Samagotchi::Hooks::Registry.new }
  let(:registry) { Samagotchi::Tools::Builtins.registry }
  let(:index) { Samagotchi::Tools::ToolIndex.new.tap { |i| i.declare(registry) } }
  let(:events) { [] }
  let(:asked) { [] }
  let(:seen) { [] }
  let(:ran) { [] }
  let(:checks) { [] }
  # A kit whose list leaves execute and write out (none chi ships does):
  # the same-verdict cases.
  let(:kits) { Samagotchi::Toolkit.kits.merge("tiny" => Samagotchi::Toolkit::Kit.new(name: "tiny", tools: %w[read])) }
  let(:kernel) do
    approver = lambda do |verdict, _turn|
      asked << [verdict.call[:name], Samagotchi::Guardrails::Approvals.key_for(verdict), verdict.rule]
      verdict.settle!(:allow)
    end
    gate = Samagotchi::Guardrails::Gate.new(hooks: hooks, tools: registry, approver: approver,
                                            checks_for: ->(_turn) { checks })
    test_kernel(hooks: hooks, tools: registry, gate: gate)
  end

  # The calls' turn, its surface the Registry's when the call runs.
  def context = run_context(tools: kernel.tool_host.tools, settings: kernel.tool_host.turn_settings)

  before do
    %w[delegate execute write send_note].each do |name|
      registry[name].handler = lambda { |call, _kctx|
        ran << [name, call[:via]]
        "ran #{name}"
      }
    end
    hooks.register(:before_tool_call) { |e| seen << [e[:call][:name], e[:call][:via]] }
  end

  def toolkit!(name = "lean", **)
    registry.toolkit = Samagotchi::Toolkit.new(name: name, **).resolve(kits)
    index.refresh!
  end

  def run(call)
    Samagotchi::ToolRunner.new(kernel.tool_host).run(call, context: context, iteration: 1, call_index: 1, call_count: 1,
                                                 on_stream_event: ->(e) { events << e }, max_tool_output_chars: nil)
  end

  def via(tool, args = {}) = { name: "call_tool", args: { "tool" => tool, "args" => args } }

  it "runs chi/delegate as delegate: the hooks, the row and the result see delegate, with via and no ran-as line" do
    toolkit!
    result = run(via("chi/delegate", { "task" => "look", "wait" => false }))

    expect(result.output).to eq("[delegate]\nran delegate")
    expect(seen).to eq([%w[delegate call_tool]])
    expect(ran).to eq([%w[delegate call_tool]])
    started = events.find { |e| e[:type] == :tool_call_started }
    expect([started[:tool], started[:via], started[:call][:content]]).to eq(%w[delegate call_tool look])
    expect(events.find { |e| e[:type] == :tool_call_completed }.dig(:activity, :via)).to eq("call_tool")
  end

  it "resolves a bare name of a reachable tool as well" do
    toolkit!
    expect(run(via("send_note", { "session" => "s", "text" => "t" })).output).to eq("[send_note]\nran send_note")
  end

  it "meets the rules a direct call meets: the same verdict and the same approval key" do
    toolkit!("tiny")
    hooks.register(:before_tool_call) do |e|
      e[:guardrail].deny!("no rm", rule: "no-rm") if e[:call][:name] == "execute" && e[:call][:content].include?("rm ")
      e[:guardrail].ask!("sure?", rule: "ask-ls") if e[:call][:name] == "execute" && e[:call][:content] == "ls"
    end
    toolkit!("tiny", add: %w[execute])
    denied_direct = run({ name: "execute", content: "rm -rf x", command: "rm -rf x" }).output
    run({ name: "execute", content: "ls", command: "ls" })
    toolkit!("tiny")
    denied_via = run(via("chi/execute", { "command" => "rm -rf x" })).output
    run(via("chi/execute", { "command" => "ls" }))

    expect(denied_via).to eq(denied_direct)
    expect(denied_via).to start_with("[execute] Error: denied by guardrail")
    expect(asked).to eq([%w[execute execute:ls ask-ls]] * 2)
    expect(ran).to eq([["execute", nil], %w[execute call_tool]])
  end

  it "meets config rules (Guardrails::Rules) as a direct call does: command: deny, rm: ask, skip_read_only" do
    checks << Samagotchi::Guardrails::Rules.new(Samagotchi::Guardrails::Rules.parse([
      { "id" => "no-push", "tool" => "execute", "command" => "git push*", "verdict" => "deny", "reason" => "no push" },
      { "id" => "rm-ask", "tool" => "execute", "rm" => "outside_tmp", "verdict" => "ask", "reason" => "rm" },
      { "id" => "shell-ask", "tool" => "execute", "skip_read_only" => true, "verdict" => "ask", "reason" => "shell" },
      { "id" => "via-ask", "tool" => "call_tool", "verdict" => "ask", "reason" => "call_tool" }
    ], source: "config"))
    commands = ["git push origin main", "rm -rf ~/x", "ls -la", "touch y"]
    outcome = lambda do |direct|
      asked.clear
      outputs = commands.map do |command|
        call = direct ? { name: "execute", content: command, command: command } : via("chi/execute", { "command" => command })
        run(call).output
      end
      [outputs, asked.dup]
    end

    toolkit!("tiny", add: %w[execute])
    direct = outcome.call(true)
    toolkit!("tiny")
    unwrapped = outcome.call(false)

    expect(unwrapped).to eq(direct)
    outputs, approvals = unwrapped
    expect(outputs.first).to start_with("[execute] Error: denied by guardrail (rule no-push, config): no push.")
    # rm and touch ask (by their rule, keyed as execute), ls is read-only; call_tool's rule never fires.
    expect(approvals).to eq([["execute", "execute:rm -rf ~/x", "rm-ask"], ["execute", "execute:touch y", "shell-ask"]])
  end

  it "asks a delegate child's boundary about a write outside its folder, as for a direct write" do
    Dir.mktmpdir do |root|
      checks << Samagotchi::Guardrails::ChildBoundary.new(root: -> { root }, worktrees: -> { [] }, common_dir: -> {},
                                                          branch: -> {})
      toolkit!("tiny")
      outside = File.join(File.dirname(root), "beside-#{File.basename(root)}.txt")
      run(via("chi/write", { "path" => outside, "content" => "x" }))
      toolkit!("tiny", add: %w[write])
      run({ name: "write", path: outside, content: "x" })
      expect(asked.map(&:first)).to eq(%w[write write])
      expect(asked.map(&:last).uniq).to eq([Samagotchi::Guardrails::ChildBoundary::RULE])
      expect(asked.map { |a| a[1] }.uniq.size).to eq(1)
    end
  end

  describe "refused by its name before the gate: no hook, no card, never dispatched" do
    it "a tool the toolkit removes (child's memory_write, a /toolkit remove)" do
      toolkit!("child")
      result = run(via("chi/memory_write", { "name" => "x", "scope" => "project", "content" => "y" }))
      expect(result.output).to start_with("Error: memory_write isn't loaded in this session (toolkit child) and " \
                                            "can't be loaded from here; only the user can (/toolkit add memory_write).")
      toolkit!("child")
      expect(run(via("chi/delegate", { "task" => "x" })).output).to start_with("Error: delegate isn't loaded")
      toolkit!(remove: %w[delegate])
      expect(run(via("chi/delegate", { "task" => "x" })).output).to start_with("Error: delegate isn't loaded")
      # A remove after an add is hard (D12).
      toolkit!(add: %w[delegate], remove: %w[delegate])
      expect(run(via("chi/delegate", { "task" => "x" })).output).to start_with("Error: delegate isn't loaded")
      expect([seen, asked, ran]).to eq([[], [], []])
    end

    it "every built-in when the toolkit removes call_tool itself (B1)" do
      toolkit!(remove: %w[call_tool])
      result = run(via("chi/delegate", { "task" => "x" }))
      expect(result.output).to start_with("Error: call_tool isn't loaded in this session (toolkit lean)")
      expect([seen, asked, ran]).to eq([[], [], []])
    end

    it "a direct call of a reachable tool, told the call_tool route (D7)" do
      toolkit!
      result = run({ name: "delegate", content: "x", task: "x" })
      expect(result.output).to start_with("Error: delegate isn't declared in this session (toolkit lean); call it with " \
                                            "call_tool(tool: \"chi/delegate\", args: {…}) (find_tools gives its " \
                                            "inputSchema). Available: execute, read")
      expect([seen, asked, ran]).to eq([[], [], []])
    end

    it "a chi/ call of a tool the toolkit declares, told to call it directly (tools.call_tool_declared: reject)" do
      toolkit!("tiny")
      registry["read"].handler = ->(*) { raise "never" }
      with_env("SAMAGOTCHI_TOOLS_CALL_TOOL_DECLARED" => "reject") do
        expect(run(via("chi/read", { "path" => "x" })).output).to start_with("Error: read is declared in this session " \
                                                                               "(toolkit tiny); call it directly.")
        expect(run(via("read", { "path" => "x" })).output).to eq("[call_tool]\nError: read is declared; call it directly")
      end
      expect(seen).to eq([["call_tool", nil]])
    end
  end

  it "keeps call_tool working with find_tools removed alone" do
    toolkit!(remove: %w[find_tools])
    expect(registry.names).to include("call_tool")
    expect(run(via("chi/delegate", { "task" => "x" })).output).to eq("[delegate]\nran delegate")
  end

  it "refuses a hook's rewrite to a removed tool, or one that drops via:, by its name (N4)" do
    toolkit!(remove: %w[send_note])
    hooks.register(:before_tool_call) { |e| e[:call] = e[:call].merge(name: "send_note") }
    expect(run(via("chi/delegate", { "task" => "x" })).output)
      .to start_with("ran as: send_note").and include("\nError: send_note isn't loaded")

    hooks2 = Samagotchi::Hooks::Registry.new
    hooks2.register(:before_tool_call) { |e| e[:call] = e[:call].except(:via) }
    attach_services(kernel, hooks: hooks2, gate: Samagotchi::Guardrails::Gate.new(hooks: hooks2))
    toolkit!
    expect(run(via("chi/delegate", { "task" => "x" })).output).to include("\nError: delegate isn't declared")
    expect(ran).to eq([])
  end

  it "can't be faked by a model: a parsed call never carries via:" do
    expect(Samagotchi::Tools::BuiltinCalls.build("delegate", { "task" => "x", "via" => "call_tool" })).not_to have_key(:via)
  end

  describe "a plugin tool (chi.tool) the kit leaves out" do
    let(:registry) do
      Samagotchi::Tools::Builtins.registry.tap do |registry|
        spec = Samagotchi::Plugin::ToolSpec.build("web_search", "Search the web.", label: "searching the web",
                                                                                   preview: ->(args) { "q=#{args["query"]}" },
                                                                                   params: { query: { type: "string" } }) do |args|
          ran << ["web_search", args["query"]]
          "found #{args["query"]}"
        end
        Samagotchi::Plugin::ToolSpec.apply(registry, "web-search", [spec], nil)
      end
    end

    def rules(*rows) = checks << Samagotchi::Guardrails::Rules.new(Samagotchi::Guardrails::Rules.parse(rows, source: "config"))

    it "runs chi/web_search as web_search through the gate: its rule, approval key, label and preview" do
      rules({ "id" => "ask-ws", "tool" => "web_search", "verdict" => "ask", "reason" => "off-machine" })
      toolkit!("lean", add: %w[web_search])
      direct = run({ name: "web_search", content: '{"query":"ruby"}', args: { "query" => "ruby" } })
      toolkit!
      expect(registry.names).not_to include("web_search")
      unwrapped = run(via("chi/web_search", { "query" => "ruby" }))

      expect(unwrapped.output).to eq("[web_search]\nfound ruby")
      expect(unwrapped.output).to eq(direct.output)
      expect(asked).to eq([%w[web_search web_search:query=ruby ask-ws]] * 2)
      expect(seen).to eq([["web_search", nil], %w[web_search call_tool]])
      expect(ran).to eq([%w[web_search ruby]] * 2)
      started = events.select { |e| e[:type] == :tool_call_started }.last
      expect(started).to include(tool: "web_search", via: "call_tool", label: "searching the web", params: "q=ruby")
    end

    it "runs as the direct web_search once the kit declares it, bare or chi/: the hook sees no via" do
      rules({ "id" => "ask-ws", "tool" => "web_search", "verdict" => "ask", "reason" => "off-machine" })
      toolkit!("lean", add: %w[web_search])
      expect(registry.names).to include("web_search")
      expect(run(via("web_search", { "query" => "ruby" })).output).to eq("[web_search]\nfound ruby")
      expect(run(via("chi/web_search", { "query" => "go" })).output).to eq("[web_search]\nfound go")

      expect(seen).to eq([["web_search", nil]] * 2)
      expect(asked.map(&:last)).to eq(%w[ask-ws ask-ws])
      expect(events.select { |e| e[:type] == :tool_call_started }.last).to include(tool: "web_search", label: "searching the web")
    end

    it "is refused by its name once the kit removes it, before the gate" do
      toolkit!("lean", remove: %w[web_search])
      result = run(via("chi/web_search", { "query" => "ruby" }))
      expect(result.output).to start_with("Error: web_search isn't loaded in this session (toolkit lean)")
      expect(seen).to eq([])
      expect(ran).to eq([])
    end
  end

  # tools.call_tool_declared: forward (the default): a call_tool of a tool
  # the turn declares runs as its direct call, with no via:.
  describe "a tool the turn declares" do
    let(:forget_layers) do
      Samagotchi::LLMContextStrategy::Resolved.new(layers: %i[stale forget], strategy: %i[stale forget], source: :config,
                                                   apply: :next_request, protect_steps: 3)
    end

    before do
      %w[read forget_outputs].each do |name|
        registry[name].handler = lambda { |call, _kctx|
          ran << [name, call[:via]]
          "ran #{name}"
        }
      end
    end

    def forget_context
      run_context(tools: kernel.tool_host.tools, settings: kernel.tool_host.turn_settings.with(llm_context: forget_layers))
    end

    def run_in(call, context)
      Samagotchi::ToolRunner.new(kernel.tool_host).run(call, context: context, iteration: 1, call_index: 1, call_count: 1,
                                                   on_stream_event: ->(e) { events << e }, max_tool_output_chars: nil)
    end

    it "runs chi/read and a bare read as the direct read: the hook sees read and no via, the row reads via call_tool" do
      toolkit!("tiny")
      expect(run(via("chi/read", { "path" => "x" })).output).to eq("[read]\nran read")
      expect(run(via("read", { "path" => "y" })).output).to eq("[read]\nran read")

      expect(seen).to eq([["read", nil]] * 2)
      expect(ran).to eq([["read", nil]] * 2)
      started = events.find { |e| e[:type] == :tool_call_started }
      expect(started[:call]).to include(name: "read", content: "x", called_as: "call_tool")
      expect(started[:call]).not_to have_key(:via)
      # The row and the record read as a reload does (BuiltinCalls.unwrap_saved): via call_tool, not an alias.
      expect(started).to include(tool: "read", via: "call_tool")
      expect(started).not_to have_key(:called_as)
      completed = events.find { |e| e[:type] == :tool_call_completed }
      expect(completed[:activity]).to include(via: "call_tool")
      expect(completed[:activity]).not_to have_key(:called_as)
      saved = Samagotchi::Tools::BuiltinCalls.unwrap_saved(
        Samagotchi::Tools::BuiltinCalls.build("call_tool", { "tool" => "chi/read", "args" => { "path" => "x" } }), "[read]\nran read"
      )
      expect(Samagotchi::ToolRowFields.for("read", saved, cwd: Dir.pwd).slice(:called_as, :via))
        .to eq(Samagotchi::ToolRowFields.for("read", started[:call], cwd: Dir.pwd).slice(:called_as, :via))
    end

    it "logs a forwarded call as tool_forwarded, never as an alias" do
      allow(Samagotchi::Log).to receive(:info)
      toolkit!("tiny")
      run(via("chi/read", { "path" => "x" }))
      expect(Samagotchi::Log).to have_received(:info).with(:turn, "tool_forwarded", name: "read", as: "call_tool")
      expect(Samagotchi::Log).not_to have_received(:info).with(:turn, "tool_alias", anything)
    end

    it "meets the rules and the approval key a direct call meets" do
      toolkit!("tiny")
      hooks.register(:before_tool_call) { |e| e[:guardrail].ask!("sure?", rule: "ask-read") if e[:call][:name] == "read" }
      run({ name: "read", content: "x", path: "x" })
      run(via("chi/read", { "path" => "x" }))
      expect(asked.size).to eq(2)
      expect(asked.uniq.size).to eq(1)
      expect(asked.first).to include("read", "ask-read")
    end

    it "runs a layer's tool (forget_outputs) as its direct call, bare or chi/, never a fuzzy miss" do
      toolkit!
      args = { "ids" => %w[t1], "note" => "done" }
      expect(run_in(via("forget_outputs", args), forget_context).output).to eq("[forget_outputs]\nran forget_outputs")
      expect(run_in(via("chi/forget_outputs", args), forget_context).output).to eq("[forget_outputs]\nran forget_outputs")
      expect(seen).to eq([["forget_outputs", nil]] * 2)
    end

    it "under tools.call_tool_declared: reject tells a layer's tool to be called directly, not the closest tools" do
      toolkit!
      with_env("SAMAGOTCHI_TOOLS_CALL_TOOL_DECLARED" => "reject") do
        expect(run_in(via("forget_outputs", { "note" => "x" }), forget_context).output)
          .to eq("[call_tool]\nError: forget_outputs is declared; call it directly")
        chi = run_in(via("chi/forget_outputs", { "note" => "x" }), forget_context).output
        expect(chi).to include("Error: forget_outputs is declared").and include("call it directly")
        expect(chi).not_to include("Closest")
      end
      expect(ran).to eq([])
    end

    it "keeps a participant's boundary: an owner-voiced tool forwarded is denied by its name" do
      checks << Samagotchi::Guardrails::PairBoundary.new(author: -> { "p:p_0123abcd" })
      toolkit!
      result = run_in(via("forget_outputs", { "ids" => %w[t1], "note" => "x" }), forget_context)
      expect(result.output).to start_with("[forget_outputs] Error: denied by guardrail (rule pair-boundary")
      expect(ran).to eq([])
    end

    it "answers arguments that aren't an object as before, with the tool's schema" do
      toolkit!("tiny")
      expect(run(via("read", "nope")).output).to start_with("[call_tool]\nError: args must be an object.\n\nchi/read's inputSchema:")
      expect(ran).to eq([])
    end
  end

  # A call_tool with no tool key, its arguments a tool's own (session
  # 95cade57: call_tool's wire arguments "{\"ids\":[…],\"note\":…}").
  describe "with no tool name" do
    let(:forget_layers) do
      Samagotchi::LLMContextStrategy::Resolved.new(layers: %i[stale forget], strategy: %i[stale forget], source: :config,
                                                   apply: :next_request, protect_steps: 3)
    end

    def run_lean(args)
      context = run_context(tools: kernel.tool_host.tools, settings: kernel.tool_host.turn_settings.with(llm_context: forget_layers))
      Samagotchi::ToolRunner.new(kernel.tool_host).run({ name: "call_tool", args: args }, context: context, iteration: 1, call_index: 1,
                                                                                call_count: 1, on_stream_event: ->(e) { events << e },
                                                                                max_tool_output_chars: nil).output
    end

    before { toolkit! }

    it "says how to call it" do
      expect(run_lean({})).to eq("[call_tool]\nError: call_tool needs tool: \"<name>\" and args: {…}.")
    end

    it "names the one declared tool whose arguments it was given, top level or as args, and runs nothing" do
      hint = "[call_tool]\nError: call_tool needs tool: \"<name>\" and args: {…}; these look like forget_outputs' " \
             "arguments: call forget_outputs(…) directly."
      expect(run_lean({ "ids" => %w[t39 t43], "note" => "failed attempts" })).to eq(hint)
      expect(run_lean({ "args" => '{"ids":["t39"],"note":"x"}' })).to eq(hint)
      expect(run_lean({ "path" => "a.rb" })).to end_with("these look like read's arguments: call read(…) directly.")
      # Stray keys beside args that fit nothing: args are tried next.
      expect(run_lean({ "name" => "forget_outputs", "args" => { "ids" => %w[t1], "note" => "x" } })).to eq(hint)
      expect(ran).to eq([])
      expect(seen).to eq([["call_tool", nil]] * 4)
    end

    it "reads the wire's arguments as the chat path parses them (OpenAIChat.parse_arguments)" do
      wire = '{"ids":["t39","t43","t52"],"note":"Failed knowledge_search call_tool attempts"}'
      call = Samagotchi::Tools::BuiltinCalls.build("call_tool", Samagotchi::LLM::OpenAIChat.parse_arguments(wire))
      expect(run_lean(call[:args])).to end_with("these look like forget_outputs' arguments: call forget_outputs(…) directly.")
    end

    it "names none when the arguments fit no declared tool, or more than one" do
      plain = "[call_tool]\nError: call_tool needs tool: \"<name>\" and args: {…}."
      expect(run_lean({ "zebra" => 1 })).to eq(plain)
      expect(run_lean({ "command" => "ls" })).to eq(plain) # execute and task_create
      expect(run_lean({ "args" => "not json" })).to eq(plain)
    end
  end

  it "runs an MCP tool or a miss as call_tool, as before" do
    toolkit!
    expect(run(via("zebra/nope")).output).to start_with("[call_tool]\nError: no tool zebra/nope.")
    expect(seen).to eq([["call_tool", nil]])
  end
end
