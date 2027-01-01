# frozen_string_literal: true

require "support/test_backend"
require "spec_helper"
require "samagotchi/engine"
require "samagotchi/llm/chat_loop"
require "samagotchi/tools/builtins"
require "samagotchi/plugin/api"
require "samagotchi/toolkit"

RSpec.describe Samagotchi::Tools::Registry do
  let(:schema) { { name: "echo", description: "echo it", parameters: { type: "object", properties: {}, required: [] } } }

  # A registry with the built-ins and one more tool, whose handler says
  # what it got.
  def extended_registry(&handler)
    Samagotchi::Tools::Builtins.registry.tap do |registry|
      registry.register("echo", schema: schema, handler: handler || ->(call, _kctx) { "echo #{call[:content]}" },
                                source: "spec")
    end
  end

  it "keeps entries in declaration order and refuses a second one with the same name" do
    registry = extended_registry
    expect(registry.names.last).to eq("echo")
    expect(Samagotchi::Tools::ToolSurface.for(registry).schemas.last).to eq(schema)
    expect(registry["echo"].core?).to be(false)
    expect { registry.register("echo", schema: schema, handler: ->(*) {}) }.to raise_error(ArgumentError)
  end

  it "keeps a plugin tool's participant: on its entry (nil for one registered without it)" do
    registry = extended_registry
    registry.register("keep", schema: schema.merge(name: "keep"), handler: ->(*) {}, source: "notes", participant: :deny)
    expect(registry["keep"].participant).to eq(:deny)
    expect(registry["echo"].participant).to be_nil
  end

  it "snapshots its entry set, toolkit and index frozen, as they are when taken" do
    registry = extended_registry
    lean = Samagotchi::Toolkit::Resolved.new(name: "lean", core: %w[read])
    registry.toolkit = lean
    snapshot = registry.snapshot
    registry.unregister("echo")
    registry.toolkit = nil

    expect(snapshot).to be_frozen
    expect(snapshot.key?("echo")).to be(true)
    expect(snapshot.toolkit).to eq(lean)
    expect(snapshot["read"]).to be(registry["read"])
    expect { snapshot.register("more", schema: schema, handler: ->(*) {}) }.to raise_error(FrozenError)
    expect(registry).not_to be_frozen
  end

  # The tool list is part of the prompt's cached prefix: it must not
  # depend on which plugin's init finished first.
  describe "bundle tools' order" do
    def spec_for(name, description = "does #{name}") = Samagotchi::Plugin::ToolSpec.build(name, description) { "ok" }

    def apply(registry, bundle, *names, description: nil)
      specs = names.map { |name| description ? spec_for(name, description) : spec_for(name) }
      Samagotchi::Plugin::ToolSpec.apply(registry, bundle, specs, nil)
    end

    it "is by bundle and name after the built-ins, whichever plugin applied its tools first" do
      first = Samagotchi::Tools::Builtins.registry
      apply(first, "mcp", "mcp_zeta", "mcp_alpha")
      apply(first, "check-in", "checkin_wait")
      second = Samagotchi::Tools::Builtins.registry
      apply(second, "check-in", "checkin_wait")
      apply(second, "mcp", "mcp_alpha", "mcp_zeta")

      builtins = Samagotchi::Tools::Builtins.default.names
      expect(first.names).to eq(builtins + %w[checkin_wait mcp_alpha mcp_zeta])
      expect(Samagotchi::Tools::ToolSurface.for(second).schemas).to eq(Samagotchi::Tools::ToolSurface.for(first).schemas)
      expect(Samagotchi::ToolDeclarations.native_schemas(Samagotchi::Tools::ToolSurface.for(second))).to eq(Samagotchi::ToolDeclarations.native_schemas(Samagotchi::Tools::ToolSurface.for(first)))
    end

    it "keeps a changed tool in its place" do
      registry = Samagotchi::Tools::Builtins.registry
      apply(registry, "mcp", "mcp_alpha", "mcp_zeta")
      expect(apply(registry, "mcp", "mcp_alpha", "mcp_zeta", description: "changed")[:changed]).to be(true)
      expect(registry.names.last(2)).to eq(%w[mcp_alpha mcp_zeta])
      expect(registry["mcp_alpha"].schema[:description]).to eq("changed")
    end
  end

  describe "a tool gated by an LLM context layer" do
    def gated_registry
      extended_registry.tap do |registry|
        registry.register("tidy", schema: schema.merge(name: "tidy"), handler: ->(*) { "tidied" }, layer: :forget)
      end
    end

    it "is offered only to a turn under its layer, after the other built-ins, before the bundles' tools" do
      registry = gated_registry
      builtins = Samagotchi::Tools::Builtins.default.names
      expect(registry.names).to eq(builtins + %w[echo])
      expect(Samagotchi::Tools::ToolSurface.for(registry).schemas).not_to include(include(name: "tidy"))
      expect(registry.names(layers: [:stale])).to eq(builtins + %w[echo])
      expect(registry.names(layers: %i[stale forget])).to eq(builtins + %w[forget_outputs tidy echo])
      expect(Samagotchi::ToolDeclarations.native_schemas(Samagotchi::Tools::ToolSurface.for(registry, layers: [:forget])).map { |s| s[:name] }).to include("tidy")
      expect(Samagotchi::Tools::ToolSurface.for(registry).declared_entry("tidy")).to be_nil
      expect(Samagotchi::Tools::ToolSurface.for(registry, layers: [:forget]).declared_entry("tidy").name).to eq("tidy")
      expect(Samagotchi::Tools::ToolSurface.for(registry).declared_entry("echo").name).to eq("echo")
    end

    it "is an unknown tool to the kernel and missing from the chat tools unless the turn runs under its layer" do
      tool_host = Samagotchi::ToolHost.new(client: instance_double(Samagotchi::Client))
      attach_services(tool_host, tools: gated_registry)
      chat = test_chat_loop(tool_host)
      names = -> { chat.tool_definitions.map { |tool| tool[:function][:name] } }

      expect(tool_host.dispatch_tool_call(name: "tidy", content: "")[:output]).to start_with("Error: no such tool. Available:")
      expect(tool_host.dispatch_tool_call(name: "tidy", content: "")[:output]).not_to include("tidy")
      expect(names.call).not_to include("tidy")

      resolved = Samagotchi::LLMContextStrategy::Resolved.new(layers: %i[stale forget], strategy: %i[stale forget],
                                                              source: :config)
      context = run_context(settings: tool_host.turn_settings.with(llm_context: resolved), tools: tool_host.tools)
      allow(chat).to receive(:turn_context).and_return(context)
      expect(tool_host.dispatch_tool_call({ name: "tidy", content: "" }, context)[:output]).to eq("[tidy]\ntidied")
      expect(names.call).to include("tidy")
    end
  end

  it "takes a preview and targets in one form, (call, surface): a one-argument one is wrapped at registration" do
    registry = described_class.new
    entry = registry.register("plain", schema: { name: "plain" }, handler: ->(*) { "" }, source: "x",
                                       preview: ->(c) { "p #{c[:name]}" }, targets: ->(c) { { command: c[:name] } })
    both = registry.register("both", schema: { name: "both" }, handler: ->(*) { "" }, source: "x",
                                     preview: (given = ->(c, s = nil) { "#{c[:name]} #{s.inspect}" }))
    expect([entry.preview_of({ name: "plain" }), entry.preview_of({ name: "plain" }, :turn)]).to eq(["p plain"] * 2)
    expect(entry.targets_of({ name: "plain" }, :turn)).to eq(command: "plain")
    # A spec's or a bundle's one-argument .call keeps working.
    expect(entry.preview.call({ name: "plain" })).to eq("p plain")
    expect(both.preview).to equal(given)
    expect(both.preview_of({ name: "both" }, :turn)).to eq("both :turn")
  end

  it "unregisters a tool, and registers the name again after that" do
    registry = extended_registry
    expect(registry.unregister("echo").name).to eq("echo")
    expect(registry.key?("echo")).to be(false)
    expect(registry.unregister("echo")).to be_nil
    registry.register("echo", schema: schema, handler: ->(*) {})
    expect(registry.names.last).to eq("echo")
  end

  it "has a frozen default with the built-ins alone, and a fresh one per call" do
    default = Samagotchi::Tools::Builtins.default
    expect(default).to be_frozen
    expect(default.entries).to all(have_attributes(source: "core"))
    expect(Samagotchi::Tools::Builtins.registry).not_to be(Samagotchi::Tools::Builtins.registry)
    expect { default.register("x", schema: schema, handler: ->(*) {}) }.to raise_error(FrozenError)
  end

  describe "ToolHost dispatch" do
    let(:tool_host) { Samagotchi::ToolHost.new(client: instance_double(Samagotchi::Client)) }

    it "uses the built-ins with no registry given, and lists them for an unknown tool" do
      expect(tool_host.tools).to be(Samagotchi::Tools::Builtins.default)
      result = tool_host.dispatch_tool_call(name: "echo", content: "hi")
      expect(result[:output]).to eq("Error: no such tool. Available: #{Samagotchi::ToolDeclarations::TOOL_SCHEMAS.map { |s| s[:name] }.join(", ")}")
      expect(result[:output]).not_to include("echo")
    end

    it "points a shell-like name at execute (case-insensitively), and lists the tools when execute is not offered" do
      %w[run Run].each do |name|
        expect(tool_host.dispatch_tool_call(name: name, content: "ls")[:output])
          .to eq("Error: no such tool. Shell commands run with `execute` (same arguments).")
      end

      no_execute = tool_host.tools.entries.reject { |entry| entry.name == "execute" }
      registry = described_class.new
      no_execute.each do |entry|
        registry.register(entry.name, schema: entry.schema, handler: entry.handler, label: entry.label,
                                    preview: entry.preview, targets: entry.targets, source: entry.source, layer: entry.layer)
      end
      attach_services(tool_host, tools: registry)
      expect(tool_host.dispatch_tool_call(name: "run", content: "ls")[:output]).to start_with("Error: no such tool. Available:")
      expect(tool_host.dispatch_tool_call(name: "run", content: "ls")[:output]).not_to include("run")
    end

    it "runs a set registry's handler with the call and the kernel's context" do
      seen = nil
      tools = extended_registry do |call, kctx|
        seen = [call[:content], kctx.reminder_store, kctx.peers, kctx.model_key]
        "done"
      end
      attach_services(tool_host, tools: tools, peers: :peers)

      result = tool_host.dispatch_tool_call({ name: "echo", content: "hi" }, run_context(model_key: "gemma4", tools: tool_host.tools))

      expect(result[:output]).to eq("[echo]\ndone")
      expect(result[:activity]).to include(tool: "echo", status: "ok")
      expect(seen).to eq(["hi", tool_host.reminder_store, :peers, "gemma4"])
      expect(tool_host.dispatch_tool_call(name: "echo", content: "")[:output]).to eq("[echo]\ndone")
    end

    it "runs a bash call as execute, its row and the log naming what the model called" do
      allow(Samagotchi::Log).to receive(:info)

      result = tool_host.dispatch_tool_call(Samagotchi::Tools::BuiltinCalls.build("bash", { "command" => "echo aliased" }))

      expect(result[:output]).to start_with("[execute]\n").and include("aliased")
      expect(result[:activity]).to include(tool: "execute", called_as: "bash", status: "ok")
      expect(Samagotchi::Log).to have_received(:info).with(:turn, "tool_alias", name: "bash", as: "execute")
    end

    it "turns a raising handler into the tool's Error line" do
      attach_services(tool_host, tools: extended_registry { |_call, _kctx| raise "boom" })
      expect(tool_host.dispatch_tool_call(name: "echo", content: "")[:output]).to eq("[echo] Error: boom")
    end
  end

  it "reads a boolean argument given as text: true only for true" do
    expect([true, "true", " TRUE "].map { |value| Samagotchi::Tools::Builtins.truthy?(value) }).to all(be(true))
    expect([false, nil, "false", "1", "yes", ""].map { |value| Samagotchi::Tools::Builtins.truthy?(value) }).to all(be(false))
  end

  it "the chat loop declares its kernel's tools" do
    tool_host = Samagotchi::ToolHost.new(client: instance_double(Samagotchi::Client))
    attach_services(tool_host, tools: extended_registry)
    names = ->(loop) { loop.tool_definitions.map { |tool| tool[:function][:name] } }

    expect(names.call(test_chat_loop(tool_host)).last).to eq("echo")
    tool_host.tools.toolkit = Samagotchi::Toolkit.new(name: "lean").resolve(Samagotchi::Toolkit.kits)
    expect(names.call(test_chat_loop(tool_host))).to eq(tool_host.tools.names)
    expect(names.call(test_chat_loop(tool_host))).not_to include("delegate")
  end

  it "an Engine gives a kernel it is given its own registry" do
    engine = Samagotchi::Engine.new(client: instance_double(Samagotchi::Client), profile: :gemma4)
    tool_host = engine_tool_host(engine)
    expect(tool_host.tools).not_to be(Samagotchi::Tools::Builtins.default)
    expect(Samagotchi::Tools::ToolSurface.for(tool_host.tools).schemas).to eq(Samagotchi::ToolDeclarations::TOOL_SCHEMAS)
    expect(engine.assist_system_prompt).to include("declaration:execute{")
  end

  describe "the session's toolkit" do
    let(:lean) { Samagotchi::Toolkit.new(name: "lean").resolve(Samagotchi::Toolkit.kits) }

    it "filters the declared tools by the toolkit and the turn's layers" do
      registry = extended_registry
      registry.toolkit = lean
      expect(registry.names).not_to include("delegate", "forget_outputs", "echo")
      expect(registry.names).to include("execute")
      expect(registry.names(toolkit: lean.changed(add: ["echo"]))).to include("echo")
      expect(registry.names(layers: [:forget])).to include("forget_outputs")
      expect(Samagotchi::Tools::ToolSurface.for(registry).schemas.map { |schema| schema[:name] }).to eq(registry.names)
      expect(Samagotchi::ToolDeclarations.native_schemas(Samagotchi::Tools::ToolSurface.for(registry)).map { |schema| schema[:name] }).to eq(registry.names)
    end

    it "doesn't offer a left-out tool, and says it is one" do
      registry = extended_registry
      registry.toolkit = lean
      expect(Samagotchi::Tools::ToolSurface.for(registry).declared_entry("delegate")).to be_nil
      expect(Samagotchi::Tools::ToolSurface.for(registry).left_out?("delegate")).to be(true)
      expect(Samagotchi::Tools::ToolSurface.for(registry).left_out?("execute")).to be(false)
      expect(Samagotchi::Tools::ToolSurface.for(registry).left_out?("nope")).to be(false)
      expect(registry.left_out_names).to eq(%w[register_reminder cancel_reminder list_reminders schedule_task list_schedules cancel_schedule list_sessions list_projects project_memory send_note ask_session forward
                                               delegate delegate_result objectives plugin_reload echo])
      expect(Samagotchi::Tools::ToolSurface.for(registry).left_out?("echo")).to be(true)
      expect(registry["delegate"]).not_to be_nil
    end

    describe "what the tool index reaches" do
      let(:registry) do
        extended_registry.tap do |registry|
          registry.register("call_tool", schema: schema.merge(name: "call_tool"), handler: ->(*) { "" }, source: "index")
          registry.index = described_class::Index.new(source: "index", call_name: "call_tool", groups: ["fs"])
        end
      end

      def kit(name = "lean", groups: nil, **changes)
        resolved = Samagotchi::Toolkit.new(name: name, **changes).resolve(Samagotchi::Toolkit.kits)
        groups.nil? ? resolved : resolved.with(groups: Samagotchi::Toolkit.group_names(groups))
      end

      it "is a built-in the kit's list leaves out; a removed one is the user's to bring back" do
        registry.toolkit = kit(remove: %w[delegate echo])
        expect(registry.reachable_names).to eq(%w[register_reminder cancel_reminder list_reminders schedule_task list_schedules cancel_schedule list_sessions list_projects project_memory send_note ask_session forward
                                                  delegate_result objectives plugin_reload])
        expect(registry.removed_names).to eq(%w[delegate echo])
        expect(Samagotchi::Tools::ToolSurface.for(registry).indexed_entry("send_note")&.name).to eq("send_note")
        expect(Samagotchi::Tools::ToolSurface.for(registry).indexed_entry("delegate")).to be_nil
        expect(Samagotchi::Tools::ToolSurface.for(registry).indexed_entry("execute")).to be_nil
        expect(Samagotchi::Tools::ToolSurface.for(registry, layers: [:forget]).indexed_entry("forget_outputs")).to be_nil
      end

      it "reaches a plugin tool the kit leaves out like a built-in, never the index's own or a layer's tool" do
        registry.register("find_tools", schema: schema.merge(name: "find_tools"), handler: ->(*) { "" }, source: "index")
        registry.index = registry.index.with(groups: [])
        registry.toolkit = kit
        expect(registry.reachable_names.last).to eq("echo")
        expect(registry.reachable_names).not_to include("find_tools", "call_tool", "forget_outputs")
        expect(registry.reachable_names(layers: [:forget])).not_to include("forget_outputs")
        expect(Samagotchi::Tools::ToolSurface.for(registry).indexed_entry("echo")&.name).to eq("echo")
        expect(Samagotchi::Tools::ToolSurface.for(registry).indexed_entry("call_tool")).to be_nil
        expect(registry.names).to include("find_tools", "call_tool")

        registry.toolkit = kit(add: %w[echo])
        expect(registry.names).to include("echo")
        expect(Samagotchi::Tools::ToolSurface.for(registry).indexed_entry("echo")).to be_nil
        registry.toolkit = kit(remove: %w[echo])
        expect(Samagotchi::Tools::ToolSurface.for(registry).indexed_entry("echo")).to be_nil
        expect(registry.removed_names).to eq(%w[echo])
      end

      it "declares the index's tools when they reach something, on full (nil) and a resolved toolkit alike" do
        registry.register("find_tools", schema: schema.merge(name: "find_tools"), handler: ->(*) { "" }, source: "index")
        registry.index = described_class::Index.new(source: "index", call_name: "call_tool", groups: [])
        expect(registry.names).not_to include("find_tools", "call_tool")
        expect(registry.names(toolkit: kit("full"))).not_to include("find_tools", "call_tool")
        expect(registry.left_out_names).to eq([])
        expect(registry.names(toolkit: kit)).to include("find_tools", "call_tool")
        expect(registry.left_out_names(toolkit: kit)).not_to include("find_tools", "call_tool")
        expect(registry.left_out_names(toolkit: kit(remove: %w[call_tool]))).to include("call_tool")

        # call_tool removed: nothing is reachable, so no find_tools either.
        expect(registry.names(toolkit: kit(remove: %w[call_tool]))).not_to include("find_tools", "call_tool")
        expect(registry.left_out_names(toolkit: kit(remove: %w[call_tool]))).to include("call_tool")
        expect(registry.left_out_names(toolkit: kit(remove: %w[call_tool]))).not_to include("find_tools")
        # full declares every built-in: call_tool would reach nothing, so removing it leaves nothing out.
        expect(registry.left_out_names(toolkit: kit("full", remove: %w[call_tool]))).to eq([])

        registry.index = registry.index.with(groups: ["fs"]) # an MCP server at load: every toolkit
        expect(registry.names).to include("find_tools", "call_tool")
        expect(registry.names(toolkit: kit(remove: %w[find_tools]))).to eq(registry.names(toolkit: kit) - ["find_tools"])
        expect(registry.names(toolkit: kit(remove: %w[call_tool]))).to include("find_tools") # MCP's, as on main
      end

      it "declares index tools only for a reached source group or reachable built-in" do
        registry.register("find_tools", schema: schema.merge(name: "find_tools"), handler: ->(*) {}, source: "index")
        registry.index = registry.index.with(groups: %w[chrome postgres])
        no_groups = kit("full", groups: [])
        chrome = kit("full", groups: ["ch*"])

        expect(registry.names(toolkit: no_groups)).not_to include("find_tools", "call_tool")
        expect(registry.names(toolkit: chrome)).to include("find_tools", "call_tool")
        expect(registry.names(toolkit: kit("lean", groups: []))).to include("find_tools", "call_tool")
        expect(registry.index.groups).to eq(%w[chrome postgres])
      end

      # A Bridge thread reads the declared tools (setting chips) while the
      # turn thread registers a plugin's replaced tools: the walk is over a
      # snapshot, so a register mid-walk doesn't raise "can't add a new key
      # into hash during iteration". The register runs inside the walk here,
      # which makes the interleaving deterministic.
      it "walks a snapshot, so a tool registered meanwhile doesn't raise" do
        registry.index = registry.index.with(groups: [])
        registered = false
        allow(registry).to receive(:reachable?).and_wrap_original do |original, *args|
          unless registered
            registered = true
            registry.register("late", schema: schema.merge(name: "late"), handler: ->(*) { "" }, source: "plugin")
          end
          original.call(*args)
        end
        expect(registry.names(toolkit: kit("full"))).not_to include("call_tool")
        expect(registry["late"]).not_to be_nil
      end

      it "is nothing when the toolkit removes call_tool, or on full" do
        registry.toolkit = kit(remove: %w[call_tool])
        expect(registry.reachable_names).to eq([])
        expect(Samagotchi::Tools::ToolSurface.for(registry).indexed_entry("send_note")).to be_nil
        registry.toolkit = nil
        expect(registry.reachable_names).to eq([])
        expect(registry.removed_names).to eq([])
      end
    end

    it "declares everything with none (full), as before" do
      registry = extended_registry
      expect(Samagotchi::Tools::ToolSurface.for(registry).schemas).to eq(Samagotchi::ToolDeclarations::TOOL_SCHEMAS + [schema])
      expect(registry.left_out_names).to eq([])
    end

    it "lets a plugin change a tool the toolkit leaves out" do
      registry = Samagotchi::Tools::Builtins.registry
      spec = ->(description) { Samagotchi::Plugin::ToolSpec.build("mcp_alpha", description) { "ok" } }
      Samagotchi::Plugin::ToolSpec.apply(registry, "mcp", [spec.call("one")], nil)
      registry.toolkit = Samagotchi::Toolkit.new(name: "lean", remove: ["mcp_alpha"]).resolve(Samagotchi::Toolkit.kits)
      expect(Samagotchi::Plugin::ToolSpec.apply(registry, "mcp", [spec.call("two")], nil)[:changed]).to be(true)
      expect(registry["mcp_alpha"].schema[:description]).to eq("two")
      expect(Samagotchi::Plugin::ToolSpec.apply(registry, "mcp", [], nil)[:changed]).to be(true)
      expect(registry["mcp_alpha"]).to be_nil
    end
  end

  # chi.tool(declare:), its seats: the nil toolkit's declared? (full),
  # Resolved#everything? (full with an add stays a Resolved), and the split
  # of what call_tool reaches from what brings the index's tools in.
  describe "a plugin tool with declare:" do
    def spec_for(name, declare) = Samagotchi::Plugin::ToolSpec.build(name, "does #{name}", declare: declare) { "ok" }

    # The built-ins, the index's two tools (source "index", reaching
    # +groups+ at load) and the bundle tools +specs+ (as chi.tool makes them).
    def registry_with(*specs, groups: [])
      Samagotchi::Tools::Builtins.registry.tap do |registry|
        %w[find_tools call_tool].each do |name|
          registry.register(name, schema: schema.merge(name: name), handler: ->(*) { "" }, source: "index")
        end
        Samagotchi::Plugin::ToolSpec.apply(registry, "knowledge", specs, nil)
        registry.index = described_class::Index.new(source: "index", call_name: "call_tool", groups: groups,
                                                    loaded: registry.registered)
      end
    end

    def kit(name, **changes) = Samagotchi::Toolkit.new(name: name, **changes).resolve(Samagotchi::Toolkit.kits)

    # What a turn's request and prompt read of +registry+ under +toolkit+.
    def seen(registry, toolkit)
      surface = Samagotchi::Tools::ToolSurface.for(registry, toolkit: toolkit)
      { schemas: surface.schemas, index_only: surface.index_only.map(&:name), left_out: surface.left_out,
        removed: surface.removed, stranded: surface.stranded,
        deferred: Samagotchi::Tools::DeferredTools.list(surface, []).map(&:name) }
    end

    let(:kit_tool) { spec_for("knowledge_add", :kit) }
    let(:always_tool) { spec_for("knowledge_search", :always) }

    it "refuses another declare: value at chi.tool, with one line" do
      expect { spec_for("x", :sometimes) }.to raise_error(ArgumentError, "tool x: declare must be :kit or :always (got :sometimes)")
      expect(spec_for("x", nil).declare).to be_nil
    end

    it "leaves full (nil) as it was with a :kit tool: the same tools, index tools, left-out and deferred lists" do
      plain = registry_with
      with_kit = registry_with(kit_tool)
      expect(seen(with_kit, nil)).to eq(seen(plain, nil))
      expect(with_kit.names).not_to include("knowledge_add", "find_tools", "call_tool")
      expect(with_kit.left_out_names).to eq([])
      expect(with_kit.reachable_names).to eq([])
    end

    it "declares an :always tool on full and lean; only that changes" do
      plain = registry_with
      with_always = registry_with(always_tool)
      expect(with_always.names).to eq(plain.names + ["knowledge_search"])
      expect(with_always.names(toolkit: kit("lean"))).to eq(plain.names(toolkit: kit("lean")) + ["knowledge_search"])
      expect(with_always.names(toolkit: kit("child"))).to include("knowledge_search")
      expect(with_always.names(toolkit: kit("lean", remove: ["knowledge_search"]))).not_to include("knowledge_search")
      expect(seen(with_always, nil).except(:schemas)).to eq(seen(plain, nil).except(:schemas))
    end

    it "on full with an MCP group: the same declared tools, the :kit tool reachable through call_tool, never left out" do
      plain = registry_with(groups: ["linear"])
      with_kit = registry_with(kit_tool, groups: ["linear"])
      expect(with_kit.names).to eq(plain.names)
      expect(with_kit.names).to include("find_tools", "call_tool")
      expect(with_kit.reachable_names).to eq(["knowledge_add"])
      expect(with_kit.left_out_names).to eq([])
      expect(Samagotchi::Tools::ToolSurface.for(with_kit).indexed_entry("knowledge_add")&.name).to eq("knowledge_add")
    end

    it "never brings the index's tools into a session that had none: a :kit tool alone reaches nothing for them" do
      full_add = kit("full", add: ["delegate"])
      expect(registry_with(kit_tool).names(toolkit: full_add)).not_to include("find_tools", "call_tool")
      expect(registry_with(kit_tool).names(toolkit: full_add)).to eq(registry_with.names(toolkit: full_add))
    end

    it "keeps full + an add of a tool full declares anyway the same as full (nil)" do
      [[], ["linear"]].each do |groups|
        registry = registry_with(kit_tool, always_tool, groups: groups)
        full_add = kit("full", add: ["delegate"])
        expect(full_add.everything?).to be(false)
        expect(seen(registry, full_add)).to eq(seen(registry, nil)), "groups: #{groups}"
        expect(registry.reachable_names(toolkit: full_add)).to eq(registry.reachable_names(toolkit: nil))
      end
    end

    it "declares a :kit tool where it is added (a kit's add:, /toolkit add on full too); a remove leaves it out" do
      registry = registry_with(kit_tool)
      expect(registry.names(toolkit: kit("full", add: ["knowledge_add"]))).to include("knowledge_add")
      expect(registry.names(toolkit: kit("lean", add: ["knowledge_add"]))).to include("knowledge_add")
      expect(registry.names(toolkit: kit("lean"))).not_to include("knowledge_add")
      expect(registry.left_out_names(toolkit: kit("lean"))).not_to include("knowledge_add")
      expect(registry.reachable_names(toolkit: kit("lean"))).to include("knowledge_add")
      removed = kit("lean", remove: ["knowledge_add"])
      expect(registry.reachable_names(toolkit: removed)).not_to include("knowledge_add")
      expect(registry.removed_names(toolkit: removed)).to eq(["knowledge_add"])
      expect(registry.left_out_names(toolkit: removed)).to include("knowledge_add")
    end

    it "counts a changed declare: as a change when a plugin replaces its tools" do
      registry = registry_with(spec_for("knowledge_add", nil))
      expect(registry.names).to include("knowledge_add")
      expect(Samagotchi::Plugin::ToolSpec.apply(registry, "knowledge", [kit_tool], nil)[:changed]).to be(true)
      expect(registry["knowledge_add"].declare).to eq(:kit)
      expect(registry.names).not_to include("knowledge_add")
      expect(Samagotchi::Plugin::ToolSpec.apply(registry, "knowledge", [kit_tool], nil)[:changed]).to be(false)
    end
  end
end
