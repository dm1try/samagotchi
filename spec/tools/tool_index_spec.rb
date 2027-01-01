# frozen_string_literal: true

require "spec_helper"
require "samagotchi/guardrails"
require "samagotchi/kernel_loop"
require "samagotchi/tools/builtins"
require "samagotchi/tools/tool_index"
require "samagotchi/plugin/api"
require "samagotchi/plugin/loader"
require "samagotchi/tool_activity"
require "samagotchi/toolkit"

# chi's tool index (Tools::ToolIndex): what a source publishes, and the
# search and call tools it declares. The search and its texts run against
# the mcp bundle in mcp_bundle_spec and mcp_bundle_golden_spec.
RSpec.describe Samagotchi::Tools::ToolIndex do
  let(:index) { described_class.new }
  let(:registry) { Samagotchi::Tools::Builtins.registry }
  let(:calls) { [] }
  let(:context) { Object.new }
  let(:find_name) { described_class::FIND_NAME }
  let(:call_name) { described_class::CALL_NAME }
  let(:echo) do
    tool("fs", "echo", description: "Echo the text.",
                       schema: { "type" => "object", "properties" => { "n" => { "type" => "integer" } } })
  end

  it "points a keyword answer at its own call tool (IndexHint::CALL_HINT, a leaf, names CALL_NAME)" do
    expect(Samagotchi::Tools::IndexHint::CALL_HINT).to start_with("Call one with #{call_name}(")
  end

  def tool(group, name, **) = described_class::Tool.new(group: group, name: name, acts_as: "mcp_#{group}_#{name}", **)

  def source(**)
    index.source(label: "mcp", prefix: "mcp_", context: context, acts_as: ->(group, name) { "mcp_#{group}_#{name}" },
                 call: lambda { |tool, args, ctx|
                   calls << [tool.full_name, args, ctx]
                   "ran #{tool.name}"
                 }, **)
  end

  def added(**) = source(**).tap { |s| index.add(s) }

  # The Registry's surface now (what a turn starting now would see), and a
  # handler's ToolContext carrying it: every reader of the index is given one.
  def now = Samagotchi::Tools::ToolSurface.for(registry)
  def kctx_now = instance_double(Samagotchi::ToolHost::ToolContext, surface: now)

  context "without a source" do
    it "registers both, declared only when the toolkit leaves a built-in reachable: full's tools are the ones it had" do
      before = registry.names
      expect(index.declare(registry)).to eq([find_name, call_name])
      expect(registry.names).to eq(before)
      expect(registry.left_out_names).to eq([])

      registry.toolkit = Samagotchi::Toolkit.new(name: "lean").resolve(Samagotchi::Toolkit.kits)
      expect(registry.names).to include(find_name, call_name)
      expect(registry.left_out_names).not_to include(find_name, call_name)
      expect(registry[call_name].label).to be_nil
    end
  end

  context "with a source" do
    let!(:fs) do
      added.tap do |s|
        s.publish([described_class::Group.new(name: "fs", summary: "files", tools: [echo]),
                   described_class::Group.new(name: "slow", state: :starting)])
      end
    end
    let(:find_entry) { registry[find_name] }
    let(:call_entry) { registry[call_name] }

    before { index.declare(registry) }

    it "registers the search and the call tool as the index's, not core's, the call with no label of its own" do
      expect([find_entry.source, call_entry.source]).to eq(%w[index index])
      expect(find_entry.core?).to be(false)
      expect(call_entry.label).to be_nil
      expect(registry.index.groups).to eq(%w[fs slow])
      expect(fs.declared_names).to eq([find_name, call_name])
      expect(fs.declared_tokens).to be > 50
    end

    it "describes a starting group by its name only, never with a tool list frozen empty, and keeps the description" do
      expect(find_entry.schema[:description]).to end_with("\nGroups:\n- fs: files (1 tool)\n- slow")
      fs.publish([described_class::Group.new(name: "fs", summary: "files", tools: [echo]),
                  described_class::Group.new(name: "slow", tools: [tool("slow", "wait")])])
      expect(registry[find_name].schema[:description]).to end_with("\n- slow") # declared once
      expect(index.find("wait", surface: now)).to include("slow/wait: ") # searches read what is published now
    end

    it "runs a call with its source's Context and the arguments typed by the tool's schema" do
      expect(call_entry.handler.call({ name: call_name, args: { "tool" => "fs/echo", "args" => { "n" => "2" } } }, kctx_now))
        .to eq("ran echo")
      expect(calls).to eq([["fs/echo", { "n" => 2 }, context]])
    end

    it "passes a source's ToolResult on, images and all" do
      result = Samagotchi::Plugin::ToolResult.new("shot", images: [{ path: "/tmp/a.png", name: "a.png" }])
      index.instance_variable_get(:@sources).first.instance_variable_set(:@call, ->(*) { result })
      expect(call_entry.handler.call({ name: call_name, args: { "tool" => "fs/echo" } }, kctx_now)).to be(result)
    end

    it "refuses a published refusal before the source sees the call" do
      fs.publish([described_class::Group.new(name: "fs", tools: [echo.with(refusal: "bad schema", mark: "(bad schema)")])])
      expect(index.call("fs/echo", {}, surface: now)).to eq("Error: fs/echo can't be called: bad schema")
      expect(calls).to be_empty
    end

    it "answers a group that needs the user (a sign-in) with the source's own line, in a lookup and a search" do
      fs.publish([described_class::Group.new(name: "fs", tools: [echo]),
                  described_class::Group.new(name: "linear", state: :needs_user,
                                             error: "linear needs sign-in: the user runs /mcp login linear")])

      expect(index.call("linear/search", {}, surface: now)).to eq("Error: linear needs sign-in: the user runs /mcp login linear")
      expect(index.find("", surface: now)).to include("\nlinear (linear needs sign-in: the user runs /mcp login linear)")
      expect(calls).to be_empty
    end

    it "asks the source's wait before answering a call to a group that needs the user, and finds its tools then" do
      waited = []
      fs.instance_variable_set(:@wait, lambda { |group|
        waited << group
        fs.publish([described_class::Group.new(name: "linear", tools: [tool("linear", "search")])])
      })
      fs.publish([described_class::Group.new(name: "linear", state: :needs_user, error: "linear needs sign-in")])

      expect(index.call("linear/search", {}, surface: now)).to eq("ran search")
      expect(waited).to eq(["linear"])
    end

    it "names a group that needs the user without a line of its own" do
      group = described_class::Group.new(name: "linear", state: :needs_user)

      expect(group.note).to eq("(linear needs the user)")
    end

    it "answers a call whose group a publish dropped meanwhile with an error, not a crash" do
      allow(index).to receive(:inner_args).and_wrap_original do |original, *args|
        fs.publish([])
        original.call(*args)
      end
      expect(index.call("mcp_fs_echo", {}, surface: now)).to eq("Error: the tool list changed and fs is gone; search with find_tools")
      expect(calls).to be_empty
    end

    describe "a plugin tool's paths, as call_tool always had them" do
      let(:call) { { name: call_name, args: { "tool" => "fs/echo", "args" => { "n" => 3 } } } }

      it "gives guardrails the tool it acts as, its arguments and the question's label" do
        targets = Samagotchi::Guardrails::Targets.for(call, Samagotchi::Guardrails::Context.new(cwd: Dir.pwd),
                                                      registry: registry, surface: now)
        expect([targets.tool, targets.acts_as, targets.args, targets.label])
          .to eq([call_name, "mcp_fs_echo", { "n" => 3 }, "fs: echo"])
      end

      it "names the row by its source's label with the call's preview" do
        expect(registry.index.label_of(call, now)).to eq("mcp")
        expect(Samagotchi::ToolActivity.plugin_label(call_name, registry: registry)).to be_nil
        expect(Samagotchi::ToolActivity.tool_activity_params(call_name, call, registry: registry, surface: now))
          .to eq("fs/echo n=3")
      end

      it "names the row by its source's label while the tool's server still starts, never waiting for it" do
        expect(fs).not_to receive(:wait)
        expect(index.call_label({ args: { "tool" => "slow/wait" } }, now)).to eq("mcp")
        expect(index.call_label({ args: { "tool" => "mcp_slow_wait" } }, now)).to eq("mcp")
        expect(index.call_label({ args: { "tool" => "chi/read" } }, now)).to be_nil
        expect(index.call_label({ args: { "tool" => "nope/x" } }, now)).to be_nil
        expect(index.call_label({ args: { "tool" => "nope" } }, now)).to be_nil
        # a ready group's miss stays nil, and a prefixed name once no group starts
        expect(index.call_label({ args: { "tool" => "fs/nope" } }, now)).to be_nil
        fs.publish([fs.groups.first])
        expect(index.call_label({ args: { "tool" => "mcp_slow_wait" } }, now)).to be_nil
        # a failed or needs-user group's tools won't come by themselves: no label, by either name
        %i[failed needs_user].each do |state|
          fs.publish([fs.groups.first, described_class::Group.new(name: "slow", state: state, error: "x")])
          expect(index.call_label({ args: { "tool" => "slow/wait" } }, now)).to be_nil, state.to_s
          expect(index.call_label({ args: { "tool" => "mcp_typo" } }, now)).to be_nil, state.to_s
        end
      end

      it "declares flat schemas to the native prompts" do
        schemas = Samagotchi::ToolDeclarations.native_schemas(Samagotchi::Tools::ToolSurface.for(registry)).select { |s| [find_name, call_name].include?(s[:name]) }
        expect(schemas).to eq([call_entry, find_entry].map { |e| Samagotchi::ToolDeclarations.flat_schema(e.schema) })
      end
    end

    describe "every toolkit declares them" do
      let(:kits) do
        Samagotchi::Toolkit.kits(config: { "audit" => { "base" => "lean", "add" => ["delegate"] },
                                           "bare" => { "base" => "lean", "remove" => [call_name] } },
                                 plugins: [Samagotchi::Toolkit::Kit.new(name: "coordinator", base: "lean",
                                                                        add: %w[delegate delegate_result list_sessions],
                                                                        source: "coordinator")])
      end

      def declared(name) = registry.names(toolkit: Samagotchi::Toolkit.new(name: name).resolve(kits))

      it "in full, lean, child, coordinator and a config kit, unless its remove: names one" do
        %w[full lean child coordinator audit].each do |name|
          expect(declared(name)).to include(find_name, call_name), name
        end
        expect(declared("bare")).to include(find_name)
        expect(declared("bare")).not_to include(call_name)
        expect(registry.names(toolkit: Samagotchi::Toolkit.new(name: "lean", remove: [find_name]).resolve(kits)))
          .not_to include(find_name)
      end
    end
  end

  describe "toolkit source groups" do
    let(:waited) { [] }

    it "filters search and descriptions by declared-time names and globs, while all_groups stays global" do
      source = added(wait: ->(group) { waited << group })
      source.publish([
        described_class::Group.new(name: "chrome", summary: "browser", tools: [tool("chrome", "new_page")]),
        described_class::Group.new(name: "postgres", summary: "database",
                                   state: :starting, tools: [tool("postgres", "query")])
      ])
      index.declare(registry)
      kits = Samagotchi::Toolkit.kits(config: { "web" => { "base" => "lean", "groups" => ["ch*"] } })
      registry.toolkit = Samagotchi::Toolkit.new(name: "web").resolve(kits)
      index.refresh!

      expect(index.all_groups(now).map(&:name)).to include("chrome", "postgres", "chi")
      expect(index.reached_groups(now).map(&:name)).to include("chrome", "chi")
      expect(index.reached_groups(now).map(&:name)).not_to include("postgres")
      expect(registry[find_name].schema[:description]).to include("- chrome: browser (1 tool)")
      expect(registry[find_name].schema[:description]).not_to include("postgres")
      expect(index.find("query", surface: now)).not_to include("postgres/query")
      expect(index.find("query", "postgres", surface: now)).to eq("Error: no group postgres. Groups: chi, chrome")
      expect(index.call("postgres/query", {}, surface: now)).to start_with("Error: no tool postgres/query")
      expect(index.unreached_tool("postgres/query", now)&.full_name).to eq("postgres/query")
      expect(waited).to be_empty
      expect(source.declared_groups).to eq(["chrome"])

      source.publish(source.groups + [described_class::Group.new(name: "chrome_extra", tools: [tool("chrome_extra", "late")])])
      expect(index.reached_groups(now).map(&:name)).not_to include("chrome_extra")
    end

    it "keeps claims and acts_as clashes global when one of the source groups is unreached" do
      source = index.source(label: "mcp", prefix: "mcp_", context: context,
                            acts_as: ->(*) { "mcp_same" }, call: ->(*) { "ok" })
      source.publish([
        described_class::Group.new(name: "chrome", tools: [
          described_class::Tool.new(group: "chrome", name: "read", acts_as: "mcp_same", schema: { "type" => "object" })
        ]),
        described_class::Group.new(name: "postgres", tools: [
          described_class::Tool.new(group: "postgres", name: "read", acts_as: "mcp_same", schema: { "type" => "object" })
        ])
      ])
      index.add(source)
      index.declare(registry)
      registry.toolkit = Samagotchi::Toolkit::Resolved.new(name: "web", all_core: true, groups: ["chrome"])
      index.refresh!

      expect(index.reached_groups(now).map(&:name)).to include("chrome")
      expect(index.reached_groups(now).map(&:name)).not_to include("postgres")
      expect(index.deferrable(now)).to be_empty
      expect(index.call_targets({ "tool" => "postgres/read" }, now))
        .to eq(acts_as: "mcp_same", args: {}, label: "postgres: read")
      expect(index.unreached_tool("postgres/read", now)&.full_name).to eq("postgres/read")
    end
  end

  # What a hit loads on a host that loads tools (lean tools P2c): the wire
  # names of a keyword answer's callable, deferrable matches.
  describe "#find's loaded names" do
    before do
      added.publish([described_class::Group.new(name: "fs", tools: [
        echo, tool("fs", "echo_bad", description: "Echo badly.", refusal: "bad schema"),
        described_class::Tool.new(group: "fs", name: "echo_dot", acts_as: "mcp.fs.echo",
                                  description: "Echo dotted.")
      ])])
      index.declare(registry)
      registry.toolkit = Samagotchi::Toolkit.new(name: "lean").resolve(Samagotchi::Toolkit.kits)
      index.refresh!
    end

    it "are a keyword answer's matches: a built-in by name, a source tool by acts_as, never a refused or odd name" do
      expect(index.find("echo", surface: now).loaded).to eq(%w[mcp_fs_echo])
      expect(index.find("sessions", surface: now).loaded).to eq(%w[list_sessions ask_session schedule_task send_note delegate])
      expect(index.find("sessions", server: "fs", surface: now)).to start_with("(searched every group)")
      expect(index.find("sessions", server: "fs", surface: now).loaded).to eq(%w[list_sessions ask_session schedule_task send_note delegate])
    end

    it "find forward by what it is for, and keep send_note, ask_session and delegate in the answers that are theirs" do
      expect(index.find("forward message to another project", surface: now).loaded.first).to eq("forward")
      { "ask another session" => "ask_session", "note to another session" => "send_note",
        "send a message to another session" => "send_note", "delegate a task" => "delegate" }.each do |query, tool|
        expect(index.find(query, surface: now).loaded.first).to eq(tool), query
      end
    end

    it "are none for the names listing, a miss or an unknown group" do
      expect(index.find("", surface: now).loaded).to eq([])
      expect(index.find("zebra", surface: now).loaded).to eq([])
      expect(index.find("echo", "nope", surface: now).loaded).to eq([])
    end
  end

  describe "the chi group: built-ins the toolkit leaves out" do
    def kit(name = "lean", kits: Samagotchi::Toolkit.kits, **) = Samagotchi::Toolkit.new(name: name, **).resolve(kits)

    def lean! = (registry.toolkit = kit).tap { index.refresh! }

    let(:find_entry) { registry[find_name] }

    before { index.declare(registry) }

    it "lists them per toolkit, never a removed or layer-gated one, first in the description" do
      lean!
      chi = index.all_groups(now).first
      expect(chi.name).to eq("chi")
      expect(chi.tools.map(&:name)).to eq(%w[register_reminder cancel_reminder list_reminders schedule_task list_schedules cancel_schedule list_sessions list_projects project_memory send_note ask_session forward
                                             delegate delegate_result objectives plugin_reload])
      expect(find_entry.schema[:description]).to end_with(
        "\nGroups:\n- chi: chi's and its bundles' tools not declared in this session (16 tools)"
      )

      # child removes plugin_reload (a delegate has no switch), so find_tools doesn't find it
      registry.toolkit = kit("child")
      expect(index.all_groups(now).first.tools.map(&:name)).to eq(%w[register_reminder cancel_reminder list_reminders
                                                                     schedule_task list_schedules cancel_schedule
                                                                     list_sessions list_projects project_memory objectives])
      registry.toolkit = kit(remove: %w[delegate])
      expect(index.all_groups(now).first.tools.map(&:name)).not_to include("delegate", "forget_outputs")
      registry.toolkit = nil
      expect(index.all_groups(now)).to eq([])
    end

    it "lists a plugin tool (chi.tool) the kit leaves out after the built-ins, never find_tools or call_tool" do
      spec = Samagotchi::Plugin::ToolSpec.build("web_search", "Search the web for a query.",
                                                params: { query: { type: "string", required: true } }) { "found" }
      Samagotchi::Plugin::ToolSpec.apply(registry, "web-search", [spec], nil)
      lean!
      chi = index.all_groups(now).first
      expect(chi.tools.map(&:name)).to eq(%w[register_reminder cancel_reminder list_reminders schedule_task list_schedules cancel_schedule list_sessions list_projects project_memory send_note ask_session forward
                                             delegate delegate_result objectives plugin_reload web_search])
      expect(find_entry.schema[:description]).to end_with("bundles' tools not declared in this session (17 tools)")
      expect(index.find("search web", surface: now)).to include("chi/web_search: Search the web for a query.")
      expect(index.find("search web", surface: now).loaded).to include("web_search")
      expect(index.find("tools", surface: now).to_s).not_to include("chi/find_tools", "chi/call_tool")
      expect(index.find("", surface: now).to_s).not_to include("find_tools,", "call_tool,")
      expect(index.call_targets({ "tool" => "chi/web_search", "args" => { "query" => "x" } }, now))
        .to eq(acts_as: "web_search", args: { "query" => "x" }, label: "chi: web_search")

      registry.toolkit = kit(add: %w[web_search])
      expect(index.all_groups(now).first.tools.map(&:name)).not_to include("web_search")
      expect(index.call("web_search", {}, surface: now)).to eq("Error: web_search is declared; call it directly")
    end

    it "answers a search with the tool's name, its registered schema, and how to call it" do
      registry = Samagotchi::Tools::Builtins.registry(command_description: false)
      index = described_class.new
      index.declare(registry)
      registry.toolkit = kit("tiny", kits: Samagotchi::Toolkit.kits(config: { "tiny" => { "base" => "lean",
                                                                                          "remove" => [] } })
                                                .merge("tiny" => Samagotchi::Toolkit::Kit.new(name: "tiny",
                                                                                              tools: %w[read])))
      answer = index.find("run shell command", surface: Samagotchi::Tools::ToolSurface.for(registry))
      expect(answer).to start_with("Call one with call_tool(tool: \"<group>/<tool>\", args: {…}).\n\nchi/execute: ")
      schema = Samagotchi::ToolDeclarations.chat_schemas([registry["execute"].schema]).first[:parameters]
      expect(answer).to include("inputSchema: #{JSON.generate(schema)}")
      expect(schema[:properties]).to have_key(:command)
      expect(schema[:properties]).not_to have_key(:description) # execute.description: false
    end

    it "notes that a search given the old server: parameter searched every group" do
      lean!
      expect(find_entry.handler.call({ name: find_name, args: { "query" => "delegate", "server" => "x" } }, kctx_now))
        .to start_with("(searched every group)\nCall one with call_tool")
      expect(index.find("delegate", "chi", surface: now)).to include("chi/delegate: ")
    end

    it "searches and calls on the turn's surface (the handler's ToolContext), not the Registry as it is now" do
      lean!
      turn = Samagotchi::Tools::ToolSurface.for(registry)
      kctx = instance_double(Samagotchi::ToolHost::ToolContext, surface: turn)
      spec = Samagotchi::Plugin::ToolSpec.build("web_search", "Search the web for a query.",
                                                params: { query: { type: "string", required: true } }) { "found" }
      Samagotchi::Plugin::ToolSpec.apply(registry, "web-search", [spec], nil)

      expect(index.find("search web", surface: now)).to include("chi/web_search: ")
      expect(find_entry.handler.call({ name: find_name, args: { "query" => "search web" } }, kctx))
        .not_to include("chi/web_search")
      expect(index.deferred_name("chi/web_search", now)).to eq("web_search")
      expect(index.deferred_name("chi/web_search", turn)).to be_nil
      call = { name: call_name, args: { "tool" => "chi/web_search", "args" => { "query" => "x" } } }
      expect(index.unwrap(call, turn)).to be_nil
      expect(index.unwrap(call, now)).to include(name: "web_search", via: call_name)
    end

    it "gives call_tool's row and targets what the turn reaches, not a tool registered after it" do
      lean!
      turn = Samagotchi::Tools::ToolSurface.for(registry)
      call_entry = registry[call_name]
      spec = Samagotchi::Plugin::ToolSpec.build("web_search", "Search the web for a query.",
                                                params: { query: { type: "string", required: true },
                                                          n: { type: "integer" } }) { "found" }
      Samagotchi::Plugin::ToolSpec.apply(registry, "web-search", [spec], nil)
      call = ->(tool) { { name: call_name, args: { "tool" => tool, "args" => { "query" => "x", "n" => "2" } } } }

      # The Registry now has it: its row and its typed args.
      expect(call_entry.preview_of(call["chi/web_search"], now)).to eq("chi/web_search query=x n=2")
      expect(call_entry.targets_of(call["chi/web_search"], now)).to include(args: { "query" => "x", "n" => 2 })
      # The turn's surface doesn't: the row names no args and the args go
      # untyped, as for a chi/ name the session never had.
      expect(call_entry.preview_of(call["chi/web_search"], turn)).to eq("chi/web_search")
      expect(call_entry.targets_of(call["chi/web_search"], turn))
        .to eq(call_entry.targets_of(call["chi/nope"], turn).merge(acts_as: "web_search", label: "chi: web_search"))
    end

    it "never runs a chi tool as a source call (fail closed: only the unwrap runs it)" do
      lean!
      expect(index.call("chi/delegate", { "task" => "x" }, surface: now)).to eq("Error: chi/delegate can't be called through call_tool here")
      expect(index.call("delegate", "nope", surface: now)).to start_with("Error: args must be an object.")
      expect(index.call_targets({ "tool" => "chi/delegate", "args" => { "task" => "x" } }, now))
        .to eq(acts_as: "delegate", args: { "task" => "x" }, label: "chi: delegate")
    end

    it "describes the source groups as they were at load: a publish before the first apply changes no bytes (B4)" do
      fs = added
      fs.publish([described_class::Group.new(name: "fs", tools: [echo])])
      index = described_class.new
      index.add(fs)
      registry = Samagotchi::Tools::Builtins.registry
      index.declare(registry)
      fs.publish([described_class::Group.new(name: "fs", summary: "now", tools: [echo, tool("fs", "more")])])
      registry.toolkit = kit
      index.refresh!
      first = registry[find_name].schema[:description]
      expect(first).to end_with("\n- chi: chi's and its bundles' tools not declared in this session (16 tools)\n- fs (1 tool)")

      again = described_class.new.tap { |i| i.add(fs) }
      other = Samagotchi::Tools::Builtins.registry
      fs.publish([described_class::Group.new(name: "fs", tools: [echo])])
      again.declare(other)
      other.toolkit = kit
      again.refresh!
      expect(other[find_name].schema).to eq(registry[find_name].schema)
    end
  end

  it "leaves out a name another tool has, with a load failure, and declares the other" do
    added
    registry.register(find_name, schema: { name: find_name }, handler: ->(*) { "" }, source: "other")
    failures = Samagotchi::Guardrails::LoadFailures.new
    expect(index.declare(registry, failures: failures)).to eq([call_name])
    expect(registry[find_name].source).to eq("other")
    expect(failures.any?).to be(true)
  end

  it "leaves a source's group named chi, or one another group has, out of search and the description, said once" do
    allow(Samagotchi::Log).to receive(:warn)
    first = added
    second = added
    first.publish([described_class::Group.new(name: "fs", tools: [echo]),
                   described_class::Group.new(name: "chi", tools: [tool("chi", "echo")])])
    second.publish([described_class::Group.new(name: "fs", tools: [tool("fs", "other")])])
    index.declare(registry)

    expect(index.all_groups(now).map(&:name)).to eq(["fs"])
    expect(registry[find_name].schema[:description]).to end_with("\nGroups:\n- fs (1 tool)")
    expect(index.find("echo", surface: now)).to include("fs/echo")
    expect(index.find("echo", surface: now)).not_to include("chi/echo")
    expect(index.find("other", surface: now)).to start_with("No tool matches")
    index.all_groups(now)
    expect(Samagotchi::Log).to have_received(:warn).with(:plugins, "tool_group_dropped", hash_including(group: "chi")).once
    expect(Samagotchi::Log).to have_received(:warn).with(:plugins, "tool_group_dropped", hash_including(group: "fs")).once
  end

  # A source without a prefix: guardrails can't name a bare acts_as before
  # its tool is listed, so call_tool takes only <group>/<tool> from it, and
  # says so instead of blaming a change while the call waited.
  it "asks for <group>/<tool> on a bare acts_as of a source with no prefix" do
    added(prefix: nil).publish([described_class::Group.new(name: "fs", tools: [echo])])
    index.declare(registry)
    expect(index.call("mcp_fs_echo", {}, surface: now)).to eq("Error: call mcp_fs_echo as fs/echo")
    expect(index.call("fs/echo", {}, surface: now)).to eq("ran echo")
  end

  it "answers a declared built-in's bare name at once, without waiting for a starting server" do
    waited = []
    added(wait: ->(group) { waited << group }).publish([described_class::Group.new(name: "slow", state: :starting)])
    index.declare(registry)
    expect(index.call("read", {}, surface: now)).to eq("Error: read is declared; call it directly")
    expect(waited).to eq([])
    expect(index.call("nope", {}, surface: now)).to start_with("Error: no tool nope")
    expect(waited).to eq(["slow"])
  end

  it "takes only Group values in a publish" do
    expect { source.publish([{ name: "fs" }]) }.to raise_error(ArgumentError, /ToolIndex::Group/)
  end

  it "refuses a group in a state a lookup doesn't know, so a String \"starting\" can't go unwaited" do
    expect { described_class::Group.new(name: "fs", state: "starting") }.to raise_error(ArgumentError, /state must be one of/)
    expect { described_class::Group.new(name: "fs", state: :cached) }.to raise_error(ArgumentError, /state must be one of/)
  end

  it "refuses a tool of another group, whose call would find no source" do
    expect { described_class::Group.new(name: "fs", tools: [echo.with(group: "web")]) }
      .to raise_error(ArgumentError, "group fs: tool web/echo belongs to group web")
    expect { described_class::Group.new(name: "fs", tools: [{ name: "echo" }]) }.to raise_error(ArgumentError, /Tool values/)
  end

  it "refuses a tool with a blank acts_as, which no mcp_* rule would match" do
    expect { described_class::Tool.new(group: "fs", name: "echo", acts_as: " ") }
      .to raise_error(ArgumentError, "tool fs/echo: acts_as is blank")
  end

  describe "chi.tool_source" do
    let(:registries) { Samagotchi::Plugin::Registries.new(commands: nil, tools: registry, hooks: nil, tool_index: index) }

    def api = Samagotchi::Plugin::Api.new(bundle: "mcp", label: "plugin.rb (bundle mcp)", registries: registries)

    it "adds the source when the plugin's register returns, once per plugin" do
      chi = api
      chi.tool_source(call: ->(*) { "" }, acts_as: ->(*) { "" })
      expect(index.instance_variable_get(:@sources)).to be_empty
      expect { chi.tool_source(call: ->(*) { "" }, acts_as: ->(*) { "" }) }.to raise_error(ArgumentError, /twice/)
      chi.commit!
      expect(index.instance_variable_get(:@sources).size).to eq(1)
      expect(chi.counts[:tool_sources]).to eq(1)
    end

    it "keeps an older mcp bundle's own tools: it publishes nothing, so full declares none of the index's" do
      chi = api # mcp 0.6.x: its own tools, by their old names, and no chi.tool_source
      chi.tool("find_mcp_tools", "its own search", params: { query: { type: "string" } }) { "found" }
      chi.tool("mcp_call", "its own call", params: { tool: { type: "string" } }) { "called" }
      chi.commit!
      index.declare(registry)
      expect([registry["find_mcp_tools"].source, registry["mcp_call"].source]).to eq(%w[mcp mcp])
      expect(registry.names).to include("find_mcp_tools", "mcp_call")
      expect(registry.names).not_to include(find_name, call_name)
    end
  end

  it "ToolIndex#swap_source replaces one bundle's source and leaves another bundle's untouched" do
    alpha = index.source(bundle: "alpha", label: "alpha", call: ->(*) {}, acts_as: ->(*) { "" })
    beta = index.source(bundle: "beta", label: "beta", call: ->(*) {}, acts_as: ->(*) { "" })
    alpha.publish([described_class::Group.new(name: "alpha")])
    beta.publish([described_class::Group.new(name: "beta")])
    index.add(alpha)
    index.add(beta)
    replacement = index.source(bundle: "alpha", label: "alpha", call: ->(*) {}, acts_as: ->(*) { "" })
    replacement.publish([described_class::Group.new(name: "alpha")])

    expect(index.swap_source("alpha", replacement)).to be(alpha)
    expect(index.sources).to eq([replacement, beta])
    expect(index.send(:source_of, "alpha")).to be(replacement)
    expect(index.send(:source_of, "beta")).to be(beta)
  end

  it "ToolIndex#restore_source puts the old source back" do
    old = index.source(bundle: "alpha", label: "alpha", call: ->(*) {}, acts_as: ->(*) { "" })
    fresh = index.source(bundle: "alpha", label: "alpha", call: ->(*) {}, acts_as: ->(*) { "" })
    index.add(old)

    removed = index.swap_source("alpha", fresh)
    expect(index.restore_source("alpha", removed)).to be(fresh)
    expect(index.sources).to eq([old])
  end

  it "ToolIndex#swap_source with nil removes the bundle's source and its groups" do
    old = index.source(bundle: "alpha", label: "alpha", call: ->(*) {}, acts_as: ->(*) { "" })
    old.publish([described_class::Group.new(name: "alpha")])
    index.add(old)

    expect(index.swap_source("alpha", nil)).to be(old)
    expect(index.sources).to be_empty
    expect(index.all_groups(now)).to be_empty
  end

  it "a swapped-in source gets the declared names, tokens and groups the index last declared" do
    old = index.source(bundle: "alpha", label: "alpha", call: ->(*) {}, acts_as: ->(*) { "" })
    old.publish([described_class::Group.new(name: "alpha")])
    index.add(old)
    index.declare(registry)
    facts = [old.declared_names, old.declared_tokens, old.declared_groups]
    fresh = index.source(bundle: "alpha", label: "alpha", call: ->(*) {}, acts_as: ->(*) { "" })

    index.swap_source("alpha", fresh)

    expect([fresh.declared_names, fresh.declared_tokens, fresh.declared_groups]).to eq(facts)
  end

  it "a first source swapped in (none before) gets the declared facts" do
    index.declare(registry)
    fresh = index.source(bundle: "alpha", label: "alpha", call: ->(*) {}, acts_as: ->(*) { "" })

    index.swap_source("alpha", fresh)

    expect(fresh.declared_names).to eq([find_name, call_name])
    expect(fresh.declared_tokens).to be > 0
    expect(fresh.declared_groups).to eq([])
  end
end
