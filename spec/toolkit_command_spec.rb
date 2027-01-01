# frozen_string_literal: true

require "spec_helper"
require "samagotchi/engine"
require "samagotchi/session_commands"
require "samagotchi/toolkit_command"
require "samagotchi/turn_flow"
require "support/test_backend"

# /toolkit: lists what the next turn declares, changes the session's
# toolkit (saved at once, applied at the next turn's start), and asks first
# once the session has a model reply.
RSpec.describe Samagotchi::ToolkitCommand do
  let(:engine) { Samagotchi::Engine.new(client: test_client, profile: "gemma4") }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd) }
  let(:saved) { [] }
  let(:command) { described_class.new(engine: engine, save: ->(s) { saved << s }) }

  before do
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    engine.session = session
  end

  it "lists the declared tools with tokens, the toolkit, and what it leaves out" do
    session.toolkit = Samagotchi::Toolkit.new(name: "lean")
    output, changed, ask = command.run("")

    expect([changed, ask]).to eq([false, nil])
    lines = output.lines.map(&:chomp)
    expect(lines[0]).to eq("toolkit: lean (applies at the next turn's start)")
    expect(lines[1]).to match(/\A  declared \(16, ~\d\.\dk tokens\): execute ~\d+, read ~\d+/)
    expect(lines[2]).to eq("  groups: all")
    expect(lines[3]).to eq("  reachable (find_tools): register_reminder, cancel_reminder, list_reminders, " \
                           "schedule_task, list_schedules, cancel_schedule, list_sessions, list_projects, project_memory, send_note, ask_session, forward, delegate, " \
                           "delegate_result, objectives, plugin_reload")
    expect(lines[4]).to eq("  removed: none")
    expect(lines[5]).to eq("  toolkits: full, lean, child; /toolkit [NAME | add TOOL | remove TOOL] changes it")
    expect(command.run("child")[0].lines[3..4].map(&:chomp))
      .to eq(["  reachable (find_tools): register_reminder, cancel_reminder, list_reminders, schedule_task, list_schedules, cancel_schedule, list_sessions, list_projects, project_memory, objectives",
              "  removed: memory_write, ask_session, forward, delegate, delegate_result, plugin_reload"])
    session.toolkit = Samagotchi::Toolkit.new(name: "lean", remove: ["call_tool"])
    expect(command.run("")[0].lines[3]).to start_with("  not loaded: register_reminder, ")
    expect(saved.size).to eq(1) # the child switch only
  end

  it "lists a kit's prompt text: its first line, how many more and its tokens" do
    allow(Samagotchi::Toolkit).to receive(:config_kits)
      .and_return("coding" => { "base" => "child", "prompt" => "- Be concise in your responses\n- Show file paths clearly when working with files" },
                  "terse" => { "base" => "lean", "prompt" => "- Be concise" },
                  "steps" => { "base" => "lean", "prompt" => "- One\n- Two\n- Three" })
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    lines = command.run("")[0].lines.map(&:chomp)
    expect(lines[2]).to eq("  prompt: - Be concise in your responses (+1 line, ~20 tokens)")
    expect(lines[4]).to start_with("  reachable (find_tools): ")
    session.toolkit = Samagotchi::Toolkit.new(name: "terse")
    expect(command.run("")[0].lines[2].chomp).to eq("  prompt: - Be concise (~3 tokens)")
    session.toolkit = Samagotchi::Toolkit.new(name: "steps")
    expect(command.run("")[0].lines[2].chomp).to eq("  prompt: - One (+2 lines, ~5 tokens)")
    session.toolkit = Samagotchi::Toolkit.new(name: "lean")
    expect(command.run("")[0]).not_to include("  prompt:")
  end

  it "puts the session on another toolkit, or adds and removes a tool, saved at once" do
    output, changed, = command.run("lean")
    expect(changed).to be(true)
    expect(session.toolkit).to eq(Samagotchi::Toolkit.new(name: "lean"))
    expect(output).to end_with("From the next turn's start (a running turn keeps its tools).")

    command.run("add delegate")
    command.run("remove web_fetch")
    expect(session.toolkit).to eq(Samagotchi::Toolkit.new(name: "lean", add: ["delegate"], remove: ["web_fetch"]))
    expect(saved.size).to eq(3)
  end

  it "marks a no-op selection chosen without changing what the next turn declares" do
    session.toolkit_origin = "default"
    output, changed, = command.run("full")
    expect(changed).to be(false)
    expect(output).to end_with("(no change to what the next turn declares)")
    expect(session.toolkit_origin).to eq("chosen")
    # full declares delegate already: no "full +delegate".
    expect(command.run("add delegate")[1]).to be(false)
    expect(session.toolkit).to be_nil
    expect(saved).to eq([session])
    expect(engine.toolkit_summary).to be_nil
  end

  it "saves a no-op selection as chosen over a kept unknown origin (a newer chi's), and doesn't save it twice" do
    kept = Samagotchi::Session.from_h(session.to_h.merge("toolkit_origin" => "future"))
    engine.session = kept
    command.run("full")
    expect([saved, kept.to_h["toolkit_origin"]]).to eq([[kept], "chosen"])
    command.run("full")
    expect(saved).to eq([kept])
  end

  it "asks first for a kit that declares the same tools under another name (the not-loaded line names it)" do
    allow(Samagotchi::Toolkit).to receive(:config_kits).and_return("mykit" => { "base" => "lean" })
    session.toolkit = Samagotchi::Toolkit.new(name: "lean")
    allow(engine).to receive(:history?).and_return(true)
    output, changed, ask = command.run("mykit")
    expect(changed).to be(false)
    expect(ask&.line).to eq("/toolkit mykit --yes")
    expect(output).to start_with("Switching to mykit declares the same tools under its own name.")
  end

  it "asks first for a switch between an open and a closed kit that declare the same tools" do
    allow(Samagotchi::Toolkit).to receive(:config_kits)
      .and_return("strict-open" => { "base" => "lean", "groups" => [],
                                     "remove" => %w[read write edit memory_read memory_write task_create task_get task_list
                                                    task_stop ask_user_question web_fetch context_read
                                                    delegate delegate_result ask_session list_sessions list_projects project_memory send_note
                                                    register_reminder cancel_reminder list_reminders
                                                    schedule_task list_schedules cancel_schedule objectives plugin_reload] },
                  "nano" => { "tools" => %w[execute task_wait] })
    session.toolkit = Samagotchi::Toolkit.new(name: "strict-open")
    allow(engine).to receive(:history?).and_return(true)

    _, changed, ask = command.run("nano")

    expect(changed).to be(false)
    expect(ask&.line).to eq("/toolkit nano --yes")
    expect(session.toolkit).to eq(Samagotchi::Toolkit.new(name: "strict-open"))
  end

  it "asks first for a kit with the same tools and another prompt text, and says so; the same text is no change" do
    allow(Samagotchi::Toolkit).to receive(:config_kits)
      .and_return("terse" => { "base" => "lean", "prompt" => "- Be concise" },
                  "brief" => { "base" => "lean", "prompt" => "- Be brief" },
                  "terse2" => { "base" => "terse" },
                  "loud" => { "prompt" => "- Say more" }, "loud2" => { "base" => "loud" })
    session.toolkit = Samagotchi::Toolkit.new(name: "terse")
    allow(engine).to receive(:history?).and_return(true)
    output, changed, ask = command.run("brief")
    expect(changed).to be(false)
    expect(ask&.line).to eq("/toolkit brief --yes")
    # The not-loaded line names the kit, right after the base prompt.
    expect(output).to start_with("Switching to brief sends its kit's prompt text.\nThe tools are the front of every request")
    expect(command.run("lean")[0]).to start_with("Switching to lean drops the kit's prompt text.")
    expect(command.run("terse2")[0]).to start_with("Switching to terse2 declares the same tools under its own name.")
    expect(session.toolkit).to eq(Samagotchi::Toolkit.new(name: "terse"))
    # On full's tools only the text differs: the prompt is read again from it on.
    session.toolkit = Samagotchi::Toolkit.new(name: "loud")
    expect(command.run("full")[0]).to start_with("Switching to full drops the kit's prompt text.\n" \
                                                 "The kit's prompt text is in the system prompt: the prompt is read again from it on.")
    expect(command.run("loud2")[0]).to end_with("(no change to what the next turn declares)")
  end

  it "lists source groups and confirms a groups-only switch that changes the prompt cache" do
    allow(Samagotchi::Toolkit).to receive(:config_kits)
      .and_return("web" => { "base" => "full", "groups" => ["chrome"] },
                  "coding" => { "base" => "full", "groups" => [] })
    session.toolkit = Samagotchi::Toolkit.new(name: "web")
    expect(command.run("")[0]).to include("  groups: chrome")
    allow(engine).to receive(:history?).and_return(true)

    output, changed, ask = command.run("coding")

    expect(changed).to be(false)
    expect(ask&.line).to eq("/toolkit coding --yes")
    expect(output).to include("leaves out groups chrome")
    expect(output).to include("The tools are the front of every request")
    expect(command.listing(engine.toolkit_explained(Samagotchi::Toolkit.new(name: "coding"))))
      .to include("  groups: none")
  end

  it "keeps /toolkit add scoped to tools when a source group shares a tool name" do
    allow(Samagotchi::Toolkit).to receive(:config_kits)
      .and_return("audit" => { "base" => "full", "remove" => ["read"], "groups" => ["read"] })
    session.toolkit = Samagotchi::Toolkit.new(name: "audit")

    _, changed, = command.run("add read")

    expect(changed).to be(true)
    expect(session.toolkit.add).to eq(["read"])
    expect(engine.toolkit_explained.resolved.groups).to eq(["read"])
    expect { command.run("add read/") }.to raise_error(ArgumentError, "no tool named read/ in this session")
  end

  # D12: what the prompt carries includes the reachable and the removed
  # tools, so a remove of a tool lean leaves out (reachable) is a change.
  it "saves a remove of a tool the toolkit leaves out (it becomes unreachable), and an add after it declares it" do
    session.toolkit = Samagotchi::Toolkit.new(name: "lean")
    _, changed, = command.run("remove delegate")
    expect(changed).to be(true)
    expect(session.toolkit).to eq(Samagotchi::Toolkit.new(name: "lean", remove: ["delegate"]))
    expect(engine.toolkit_explained.removed).to eq(["delegate"])
    expect(engine.toolkit_explained.reachable).not_to include("delegate")

    command.run("add delegate")
    expect(session.toolkit).to eq(Samagotchi::Toolkit.new(name: "lean", add: ["delegate"]))
    expect(engine.toolkit_explained.declared.map(&:name)).to include("delegate")
    command.run("remove delegate")
    expect(session.toolkit).to eq(Samagotchi::Toolkit.new(name: "lean", remove: ["delegate"]))
    expect(saved.size).to eq(3)
  end

  it "asks first for that remove once the session has a model reply" do
    session.toolkit = Samagotchi::Toolkit.new(name: "lean")
    allow(engine).to receive(:history?).and_return(true)
    output, changed, ask = command.run("remove delegate")
    expect(changed).to be(false)
    expect(ask&.line).to eq("/toolkit remove delegate --yes")
    expect(output).to start_with("Switching to lean -delegate removes delegate (call_tool can't reach it).")
    expect(command.run("remove execute")[0]).to start_with("Switching to lean -execute removes execute (call_tool can't reach it).")
    session.toolkit = Samagotchi::Toolkit.new(name: "lean", remove: ["find_tools"])
    allow(engine).to receive(:history?).and_return(false)
    expect(command.run("")[0].lines[3]).to start_with("  reachable (call_tool): register_reminder")
  end

  it "refuses an unknown toolkit or tool, keeping a tool's case" do
    expect { command.run("nope") }.to raise_error(ArgumentError, "no toolkit named nope (toolkits: full, lean, child)")
    expect { command.run("add Delegate") }.to raise_error(ArgumentError, "no tool named Delegate in this session")
    expect { command.run("add") }.to raise_error(ArgumentError, /needs a tool name/)
    engine.tools.register("Mixed_Tool", schema: { name: "Mixed_Tool" }, handler: ->(*) {}, source: "mcp")
    # Registered, not published yet: the name check reads what the listing does.
    expect { command.run("add Mixed_Tool") }.to raise_error(ArgumentError, "no tool named Mixed_Tool in this session")
    # /toolkit reads the Registry as a turn's start publishes it (nothing
    # staged: apply_staged_tools! only publishes).
    engine.apply_staged_tools!
    command.run("lean")
    command.run("remove Mixed_Tool --yes")
    expect(session.toolkit.remove).to eq(["Mixed_Tool"])
  end

  it "asks first once the session has a model reply, and --yes applies it" do
    allow(engine).to receive(:history?).and_return(true)
    output, changed, ask = command.run("lean")

    expect(changed).to be(false)
    expect(session.toolkit).to be_nil
    expect(output).to start_with("Switching to lean declares call_tool, find_tools; leaves out register_reminder, cancel_reminder")
    expect([ask.line, ask.title, ask.button]).to eq(["/toolkit lean --yes", "Change the toolkit?", "Change toolkit"])
    expect(ask.text).to end_with("Nothing has changed yet: send `/toolkit lean --yes` to apply.")
    expect(command.run("lean --yes")[1]).to be(true)
    expect(command.run("add delegate", confirm: false)[1]).to be(true)
  end

  describe "in SessionCommands" do
    let(:commands) do
      Samagotchi::SessionCommands.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine), default_model: "m",
                                      registry: engine.command_registry, save: ->(s) { saved << s })
    end

    it "shows mid-turn, queues a change, and reports :toolkit as changed" do
      expect(engine.command_registry.mid_turn("/toolkit")).to eq(:anytime)
      expect(engine.command_registry.mid_turn("/toolkit lean")).to eq(:queue)
      expect(commands.run("/toolkit lean").changed).to eq([:toolkit])
    end
  end

  describe "a closed kit's listing" do
    it "says it declares only its list, and never the tools it leaves out" do
      allow(Samagotchi::Toolkit).to receive(:config_kits)
        .and_return("nano" => { "tools" => %w[execute task_wait] })
      session.toolkit = Samagotchi::Toolkit.new(name: "nano")
      output, changed, ask = command.run("")

      expect([changed, ask]).to eq([false, nil])
      lines = output.lines.map(&:chomp)
      expect(lines[0]).to eq("toolkit: nano (applies at the next turn's start)")
      expect(lines[1]).to eq("  declares only: execute, task_wait")
      expect(lines.join("\n")).not_to include("declared (")
      expect(lines.join("\n")).not_to include("not loaded")
      expect(lines.join("\n")).not_to include("reachable")
      expect(lines.join("\n")).not_to include("read")
      expect(lines.join("\n")).to include("toolkits: full, lean, child, nano; /toolkit [NAME | add TOOL | remove TOOL] changes it")
    end

    it "lists a lazy closed kit with the reachable line, not the not-loaded one" do
      allow(Samagotchi::Toolkit).to receive(:config_kits)
        .and_return("nano-lazy" => { "tools" => %w[execute task_wait call_tool] })
      session.toolkit = Samagotchi::Toolkit.new(name: "nano-lazy")
      output = command.run("")[0]

      expect(output.lines[1]).to start_with("  declares only: execute, task_wait, call_tool, find_tools")
      expect(output).to include("reachable (find_tools):")
      expect(output).not_to include("not loaded")
    end
  end
end
