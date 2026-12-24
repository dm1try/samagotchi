# frozen_string_literal: true

require "samagotchi/tool_runner"
require "samagotchi/hooks"
require "samagotchi/kernel_loop"
require "samagotchi/guardrails"
require "samagotchi/tools/builtins"
require "samagotchi/tools/builtin_calls"
require "samagotchi/tools/tool_index"
require "samagotchi/toolkit"
require "samagotchi/tools/tool_surface"
require "samagotchi/plugin/tool_spec"
require "support/test_kernel"

# A direct call of a tool the session reaches but doesn't declare, on a host
# that loads tools (TurnSettings#loads_tools; lean tools P2c, U-A): a
# built-in runs as itself through the gate, an MCP tool by its acts_as is
# wrapped into the call_tool call it stands for (D3). Without the flag the
# P2b refusal (D7) stands.
RSpec.describe "direct calls of deferred tools" do
  let(:hooks) { Samagotchi::Hooks::Registry.new }
  let(:registry) { Samagotchi::Tools::Builtins.registry }
  let(:index) { Samagotchi::Tools::ToolIndex.new }
  let(:events) { [] }
  let(:asked) { [] }
  let(:seen) { [] }
  let(:ran) { [] }
  let(:checks) { [] }
  let(:kernel) do
    approver = lambda do |verdict, _turn|
      asked << [verdict.call[:name], Samagotchi::Guardrails::Approvals.key_for(verdict), verdict.rule]
      verdict.settle!(:allow)
    end
    gate = Samagotchi::Guardrails::Gate.new(hooks: hooks, tools: registry, approver: approver,
                                            checks_for: ->(_turn) { checks })
    test_kernel(hooks: hooks, tools: registry, gate: gate)
  end

  before do
    source = index.source(label: "mcp", prefix: "mcp_", call: ->(tool, args, _ctx) { "fs ran #{tool.name} #{args.to_json}" },
                          acts_as: ->(group, tool) { "mcp_#{group}_#{tool}" })
    tool = Samagotchi::Tools::ToolIndex::Tool.new(group: "fs", name: "read_file", acts_as: "mcp_fs_read_file",
                                                  description: "Read a file.",
                                                  schema: { "type" => "object", "properties" => { "path" => { "type" => "string" } } })
    source.publish([Samagotchi::Tools::ToolIndex::Group.new(name: "fs", tools: [tool])])
    index.add(source)
    index.declare(registry)
    registry.toolkit = Samagotchi::Toolkit.new(name: "lean").resolve(Samagotchi::Toolkit.kits)
    index.refresh!
    %w[list_sessions delegate].each do |name|
      registry[name].handler = lambda { |call, _kctx|
        ran << [name, call[:via]]
        "ran #{name}"
      }
    end
    hooks.register(:before_tool_call) { |e| seen << e[:call].slice(:name, :via, :args) }
  end

  # The calls' turn (a bare kernel's settings), as the specs shape it, and
  # its surface built when a call runs (the kernel's tools under them).
  def turn = @turn ||= run_context(settings: kernel.tool_host.turn_settings)
  def context = Samagotchi::Tools::ToolSurface.bare(turn, kernel.tool_host.tools)

  def loads_tools!(value = true)
    @turn = turn.with(settings: turn.settings.with(loads_tools: value))
  end

  # A participant's turn in +mode+ (TurnContext#author, #participant_mode).
  def participant!(mode) = @turn = turn.with(author: "p:review", participant_mode: mode)

  def run(call)
    Samagotchi::ToolRunner.new(kernel.tool_host).run(call, context: context, iteration: 1, call_index: 1, call_count: 1,
                                                 on_stream_event: ->(e) { events << e }, max_tool_output_chars: nil)
  end

  def rules(*rows) = checks << Samagotchi::Guardrails::Rules.new(Samagotchi::Guardrails::Rules.parse(rows, source: "config"))

  describe "a reachable built-in" do
    it "runs by its own name through the gate: the rule fires, the approval keys as a declared call's" do
      loads_tools!
      rules({ "id" => "ask-ls", "tool" => "list_sessions", "verdict" => "ask", "reason" => "sessions" })

      result = run(Samagotchi::Tools::BuiltinCalls.build("list_sessions", {}))

      expect(result.output).to eq("[list_sessions]\nran list_sessions")
      expect(seen).to eq([{ name: "list_sessions" }])
      expect(asked).to eq([["list_sessions", "list_sessions:", "ask-ls"]])
      expect(ran).to eq([["list_sessions", nil]])
      expect(events.first).to include(type: :tool_call_started, tool: "list_sessions")
    end

    it "keeps the call_tool route's approval key, so one approval covers both routes" do
      loads_tools!
      rules({ "id" => "ask-d", "tool" => "delegate", "verdict" => "ask", "reason" => "d" })

      run(Samagotchi::Tools::BuiltinCalls.build("delegate", { "task" => "x" }))
      run(Samagotchi::Tools::BuiltinCalls.build("call_tool", { "tool" => "chi/delegate", "args" => { "task" => "x" } }))

      expect(asked.map { |a| a[1] }.uniq.size).to eq(1)
      expect(ran).to eq([["delegate", nil], %w[delegate call_tool]])
    end

    it "is refused with the call_tool route (D7) when the host doesn't load tools: no hook, no card" do
      loads_tools!(false)

      result = run(Samagotchi::Tools::BuiltinCalls.build("list_sessions", {}))

      expect(result.output).to start_with("Error: list_sessions isn't declared in this session (toolkit lean); call it with")
      expect([seen, asked, ran]).to eq([[], [], []])
    end

    it "stays refused when the toolkit removes it" do
      loads_tools!
      registry.toolkit = Samagotchi::Toolkit.new(name: "lean", remove: %w[delegate]).resolve(Samagotchi::Toolkit.kits)

      result = run(Samagotchi::Tools::BuiltinCalls.build("delegate", { "task" => "x" }))

      expect(result.output).to start_with("Error: delegate isn't loaded in this session")
      expect([seen, ran]).to eq([[], []])
    end
  end

  describe "a reachable plugin tool (chi.tool)" do
    let(:registry) do
      Samagotchi::Tools::Builtins.registry.tap do |registry|
        spec = Samagotchi::Plugin::ToolSpec.build("web_search", "Search the web.", label: "searching the web",
                                                                                   params: { query: { type: "string" } }) do |args|
          ran << ["web_search", args["query"]]
          "found #{args["query"]}"
        end
        Samagotchi::Plugin::ToolSpec.apply(registry, "web-search", [spec], nil)
      end
    end

    it "goes out deferred by its name, and runs by it through the gate as itself (not call_tool)" do
      loads_tools!
      rules({ "id" => "ask-ws", "tool" => "web_search", "verdict" => "ask", "reason" => "off-machine" })
      deferred = Samagotchi::Tools::ToolSurface.for(registry).deferred_for([])
      expect(deferred.map(&:name)).to include("web_search")
      expect(deferred.find { |tool| tool.name == "web_search" }.description).to eq("Search the web.")
      expect(index.deferred_name("chi/web_search", context.surface)).to eq("web_search")

      result = run(Samagotchi::Tools::BuiltinCalls.build("web_search", { "query" => "ruby" }))

      expect(result.output).to eq("[web_search]\nfound ruby")
      expect(seen).to eq([{ name: "web_search", args: { "query" => "ruby" } }])
      expect(asked).to eq([%w[web_search web_search:query=ruby ask-ws]])
      expect(events.first).to include(type: :tool_call_started, tool: "web_search", label: "searching the web")
    end

    it "is declared, not deferred, on full; refused with the call_tool route when the host doesn't load tools" do
      registry.toolkit = nil
      expect(Samagotchi::Tools::ToolSurface.for(registry).deferred_for([]).map(&:name)).not_to include("web_search")
      expect(registry.names).to include("web_search")

      registry.toolkit = Samagotchi::Toolkit.new(name: "lean").resolve(Samagotchi::Toolkit.kits)
      loads_tools!(false)
      result = run(Samagotchi::Tools::BuiltinCalls.build("web_search", { "query" => "ruby" }))
      expect(result.output).to start_with("Error: web_search isn't declared in this session (toolkit lean); call it with " \
                                          "call_tool(tool: \"chi/web_search\"")
      expect(ran).to eq([])
    end
  end

  describe "a reachable plugin tool named as an MCP tool's acts_as" do
    let(:registry) do
      Samagotchi::Tools::Builtins.registry.tap do |registry|
        spec = Samagotchi::Plugin::ToolSpec.build("mcp_fs_read_file", "The plugin's own.") do |_args|
          ran << ["plugin", nil]
          "plugin ran"
        end
        Samagotchi::Plugin::ToolSpec.apply(registry, "clash", [spec], nil)
      end
    end

    it "makes the bare name ambiguous to call_tool (no unwrap), and defers only the plugin's by that name" do
      loads_tools!
      result = run(Samagotchi::Tools::BuiltinCalls.build("call_tool", { "tool" => "mcp_fs_read_file", "args" => {} }))

      expect(result.output).to eq("[call_tool]\nError: mcp_fs_read_file names chi/mcp_fs_read_file and fs/read_file; " \
                                  "call one as <group>/<tool>")
      expect(seen.first).to include(name: "call_tool")
      expect(ran).to eq([])
      deferred = Samagotchi::Tools::ToolSurface.for(registry).deferred_for([])
      expect(deferred.map(&:name).count("mcp_fs_read_file")).to eq(1)
      expect(deferred.find { |tool| tool.name == "mcp_fs_read_file" }.description).to eq("The plugin's own.")
      expect(index.deferrable(Samagotchi::Tools::ToolSurface.for(registry)).map(&:acts_as)).not_to include("mcp_fs_read_file")
    end
  end

  describe "an MCP tool by its acts_as" do
    it "refuses an unreached group before hooks for either call route" do
      loads_tools!
      registry.toolkit = registry.toolkit.with(groups: [])

      direct = run(Samagotchi::Tools::BuiltinCalls.build("mcp_fs_read_file", { "path" => "a.txt" }))
      routed = run(Samagotchi::Tools::BuiltinCalls.build("call_tool", {
        "tool" => "fs/read_file", "args" => { "path" => "a.txt" }
      }))

      expect(direct.output).to eq("[mcp_fs_read_file] Error: fs/read_file isn't in this session's toolkit (lean); " \
                                  "only the user can switch (/toolkit NAME, or a kit that reaches fs).")
      expect(routed.output).to eq("[call_tool] Error: fs/read_file isn't in this session's toolkit (lean); " \
                                  "only the user can switch (/toolkit NAME, or a kit that reaches fs).")
      expect([seen, ran]).to eq([[], []])
    end

    it "names a kit that reaches the group when the registry knows one" do
      loads_tools!
      registry.toolkit = registry.toolkit.with(groups: [])
      registry.reaching_kit = ->(group) { group == "fs" ? "web" : nil }

      result = run(Samagotchi::Tools::BuiltinCalls.build("call_tool", { "tool" => "fs/read_file" }))

      expect(result.output).to eq("[call_tool] Error: fs/read_file isn't in this session's toolkit (lean); " \
                                  "only the user can switch (/toolkit web, which reaches fs).")
    end

    it "gives a participant's pair turn the toolkit-group refusal, as the owner's turns get" do
      loads_tools!
      registry.toolkit = registry.toolkit.with(groups: [])
      registry.reaching_kit = ->(group) { group == "fs" ? "web" : nil }
      participant!(:pair)

      result = run(Samagotchi::Tools::BuiltinCalls.build("call_tool", { "tool" => "fs/read_file" }))

      expect(result.output).to include("isn't in this session's toolkit")
      expect(ran).to be_empty
    end

    it "runs as the call_tool call it stands for: its row, an mcp_* rule, call_tool's approval key" do
      loads_tools!
      rules({ "id" => "mcp-ask", "tool" => "mcp_*", "verdict" => "ask", "reason" => "mcp" })

      direct = run(Samagotchi::Tools::BuiltinCalls.build("mcp_fs_read_file", { "path" => "a.txt" }))
      routed = run(Samagotchi::Tools::BuiltinCalls.build("call_tool", { "tool" => "fs/read_file", "args" => { "path" => "a.txt" } }))

      expect(direct.output).to eq(routed.output)
      expect(direct.output).to eq("[call_tool]\nfs ran read_file {\"path\":\"a.txt\"}")
      expect(seen.first).to eq(name: "call_tool", args: { "tool" => "fs/read_file", "args" => { "path" => "a.txt" } })
      expect(asked).to eq([["call_tool", "call_tool>mcp_fs_read_file:path=a.txt", "mcp-ask"]] * 2)
      expect(events.first).to include(tool: "call_tool", label: "mcp")
      expect(direct.shown_params).to eq("fs/read_file path=a.txt")
    end

    it "is an unknown tool when the host doesn't load tools" do
      loads_tools!(false)

      result = run(Samagotchi::Tools::BuiltinCalls.build("mcp_fs_read_file", { "path" => "a.txt" }))

      expect(result.output).to start_with("Error: no such tool.")
    end
  end

  # The call_tool row's label names the source of the tool it calls: an MCP
  # tool's ("mcp"), none for a chi tool or a miss (it used to be the first
  # source's label for every call_tool row).
  describe "the call_tool row's label" do
    def started_label = events.select { |e| e[:type] == :tool_call_started }.last[:label]

    it "is the MCP source's for an MCP tool" do
      run(Samagotchi::Tools::BuiltinCalls.build("call_tool", { "tool" => "fs/read_file", "args" => { "path" => "a.txt" } }))
      expect(started_label).to eq("mcp")
      expect(events.last.dig(:activity, :action)).to eq("mcp")
    end

    it "is none for a miss or a chi tool the call_tool row keeps" do
      run(Samagotchi::Tools::BuiltinCalls.build("call_tool", { "tool" => "zebra/nope" }))
      expect(started_label).to be_nil
      expect(events.last.dig(:activity, :action)).to eq("calling tool") # the TUI's line
      with_env("SAMAGOTCHI_TOOLS_CALL_TOOL_DECLARED" => "reject") do
        result = run(Samagotchi::Tools::BuiltinCalls.build("call_tool", { "tool" => "read", "args" => { "path" => "x" } }))
        expect(result.output).to eq("[call_tool]\nError: read is declared; call it directly")
      end
      expect(started_label).to be_nil
      expect(run(Samagotchi::Tools::BuiltinCalls.build("call_tool", { "tool" => "chi/delegate", "args" => "nope" })).shown_label)
        .to be_nil
    end
  end
end
