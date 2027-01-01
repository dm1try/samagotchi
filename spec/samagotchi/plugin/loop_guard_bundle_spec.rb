# frozen_string_literal: true

require "samagotchi/turn_context"
require "spec_helper"
require "tmpdir"
require "fileutils"
require "samagotchi/engine"
require "samagotchi/tool_runner"
require "samagotchi/tool_call_parser"
require "samagotchi/memory_bundle/installer"
require "samagotchi/testing/rspec"
require "samagotchi/tools/builtin_calls"
require_relative "../../support/edit_cases"

# The shipped loop-guard bundle (lib/samagotchi/bundles/loop-guard),
# installed as a user would and loaded by an Engine; its hooks vote through
# the real Gate in ToolRunner. The turn-by-turn behaviour is in
# loop_guard_replay_spec.rb.
RSpec.describe "The loop-guard bundle" do
  let(:shipped) { File.expand_path("../../../lib/samagotchi/bundles/loop-guard", __dir__) }
  let(:tmpdir) { Dir.mktmpdir("loop-guard-") }
  let(:system_dir) { Samagotchi::MemoryPaths.system_dir }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }
  let(:engine) { Samagotchi::Engine.new(client: client) }
  let(:hooks) { engine.hooks }
  let(:runner) do
    tool_host = Struct.new(:hooks, :tools, :guardrail_gate) do
      def dispatch_tool_call(call, _context) = { output: "[#{call[:name]}]\nexit: 0 (no output)", activity: { tool: call[:name], status: "ok" } }
    end
    Samagotchi::ToolRunner.new(tool_host.new(hooks))
  end

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around do |example|
    saved = ENV.to_h.slice("SAMAGOTCHI_DEFAULT_MODEL", "XDG_STATE_HOME")
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Gemma-4B-it"
    ENV["XDG_STATE_HOME"] = File.join(tmpdir, "state")
    example.run
  ensure
    %w[SAMAGOTCHI_DEFAULT_MODEL XDG_STATE_HOME].each { |key| saved.key?(key) ? ENV[key] = saved[key] : ENV.delete(key) }
  end

  before do
    FileUtils.mkdir_p(system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    @installer = Samagotchi::MemoryBundle::Installer.new(source: shipped, name: "loop-guard", scope: "system", strict: true)
    @installer.run
  end

  after do
    FileUtils.rm_rf(tmpdir)
  end

  def run(call)
    runner.run(call, context: Samagotchi::TurnContext.none(surface: Samagotchi::Tools::ToolSurface.for(nil)), iteration: 1, call_index: 1, call_count: 1, on_stream_event: ->(_) {}, max_tool_output_chars: nil)
  end

  it "installs cleanly, with no memory" do
    expect(@installer.warnings).to be_empty
    expect(engine.guardrail_failures.any?).to be false
    index = File.join(system_dir, "index.md")
    expect(File.exist?(index) ? File.read(index) : "").not_to include("loop-guard")
  end

  it "denies the 3rd identical call with the same result, through the Gate, and before_turn resets it" do
    find = { name: "execute", content: "find . -name 'config.yml' 2>/dev/null" }
    hooks.fire(:before_turn, { type: :before_turn, prompt: "update my config" })
    outputs = Array.new(3) { run(find.dup).output }

    expect(outputs[0, 2]).to all(eq("[execute]\nexit: 0 (no output)"))
    expect(outputs[2]).to start_with("[execute] Error: denied by guardrail (bundle loop-guard): repeated call. ")
    expect(outputs[2]).to include("You already ran this exact call 2 times this turn", "(exit: 0 (no output))")

    hooks.fire(:before_turn, { type: :before_turn, prompt: "try again" })
    expect(run(find.dup).output).to eq("[execute]\nexit: 0 (no output)")
  end

  # The REPL prints events in order: the stop card goes under the denied
  # call's row, not before it.
  it "posts its stop card after the denied call's row" do
    find = { name: "execute", content: "find . -name 'config.yml' 2>/dev/null" }
    seen = []
    engine.subscribe(observer: ->(event) { seen << [:card, event[:title]] if event[:type] == :card })
    hooks.fire(:before_turn, { type: :before_turn, prompt: "update my config" })

    6.times do |i|
      runner.run(find.dup, context: Samagotchi::TurnContext.none(surface: Samagotchi::Tools::ToolSurface.for(nil)), iteration: i + 1, call_index: 1, call_count: 1, max_tool_output_chars: nil,
                           on_stream_event: ->(event) { seen << [:row, i + 1] if event[:type] == :tool_call_completed })
    end

    expect(seen.last(2)).to eq([[:row, 6], [:card, "loop-guard stopped the turn"]])
  end

  it "keys an edit by its old and new text: different edits to one file are not repeats" do
    gemma = Samagotchi::ToolCallParser::Gemma.new(Samagotchi::ModelProfile.gemma4)
    d = '<|"|>'
    edit = ->(old) { gemma.parse("<|tool_call>call:edit{path:#{d}a.rb#{d},old_text:#{d}#{old}#{d},new_text:#{d}x#{d}}<tool_call|>").first }
    hooks.fire(:before_turn, { type: :before_turn, prompt: "edit" })

    expect(%w[a b c].map { |old| run(edit.call(old)).output }).to all(start_with("[edit]\nexit: 0"))
    expect(run(edit.call("c")).output).to start_with("[edit]\nexit: 0")
    expect(run(edit.call("c")).output).to start_with("[edit] Error: denied by guardrail (bundle loop-guard): repeated call. ")
  end
end

# Asked of the tools' schemas, so a new parameter of a built-in is covered
# too (the cases per tool are in the bundle's own replay_spec.rb).
RSpec.describe "The loop-guard bundle's call key", :bundle do
  let(:guard) { load_bundle(File.expand_path("../../../lib/samagotchi/bundles/loop-guard", __dir__), settings: { "ignore_tools" => [] }) }

  # Whether the last of +calls+ is denied, each returning the same result.
  def last_denied?(calls)
    guard.fire(:before_turn, prompt: "x")
    calls.map do |call|
      verdict = Samagotchi::Testing::Verdict.new(call: call)
      guard.tool_call(call, verdict: verdict)
      guard.fire(:after_tool_call, tool: call[:name], output: "ok")
      verdict.deny?
    end.last
  end

  it "compares every parameter of every built-in tool but execute's description" do
    left_out = Samagotchi::Tools::BuiltinCalls.rows.values.flat_map do |row|
      bare, *others = [{}, *row.fields.map { |field| { field => "x" } }].map { |args| Samagotchi::Tools::BuiltinCalls.build(row.name, args) }
      expect(last_denied?([bare, bare, bare])).to be(true), row.name
      row.fields.zip(others).select { |_field, other| last_denied?([bare, bare, other]) }.map { |field, _other| "#{row.name} #{field}" }
    end
    expect(left_out).to eq(["execute description"])
  end

  # The texts the row passes as given (verbatim:) are what goes in the file.
  it "compares the whitespace of every text a file tool writes" do
    collapsed = %w[write edit memory_write].flat_map do |name|
      Samagotchi::Tools::BuiltinCalls.row(name).verbatim.select do |field|
        two, four = ["  x", "    x"].map { |text| Samagotchi::Tools::BuiltinCalls.build(name, { field => text }) }
        expect(last_denied?([two, two, two])).to be(true), "#{name} #{field}"
        last_denied?([two, two, four])
      end
    end
    expect(collapsed).to eq([])
  end
end

# A result the model is no longer sent (chi's own cut, a forget, a drop) may
# be asked for again: a deny would say "you already have it".
RSpec.describe "The loop-guard bundle and a result taken out of the context", :bundle do
  let(:settings) { {} }
  let(:guard) { load_bundle(File.expand_path("../../../lib/samagotchi/bundles/loop-guard", __dir__), settings: settings) }
  let(:list) { { name: "execute", content: "ls lib" } }
  let(:conversation) { [{ role: "system", content: "s" }, { role: "user", content: "go" }] }

  before do
    guard.set(conversation: conversation)
    guard.fire(:before_turn, prompt: "go")
  end

  # One step: the call, and its result in the conversation when it ran.
  # @return [Boolean] whether it was denied
  def step(id, output = "cart.rb")
    verdict = Samagotchi::Testing::Verdict.new(call: list)
    guard.tool_call(list, verdict: verdict)
    return true if verdict.deny?

    guard.fire(:after_tool_call, tool: "execute", output: "[execute]\n#{output}", tool_id: id)
    conversation.push({ role: "model", content: "", tool_calls: [{ id: "c#{id}", name: "execute", arguments: { "command" => "ls lib" } }] },
                      { role: "tool_response", content: "[execute]\n#{output}", tool_call_id: "c#{id}", tool_ids: [id] })
    false
  end

  def cut!(*ids) = EditCases.cut!(conversation, ids.to_h { |id| [id, "[execute] (removed by chi)"] })

  it "lets the call run again once none of its results is sent whole, then counts from zero" do
    expect([step("t1"), step("t2"), step("t3")]).to eq([false, false, true])
    cut!("t1")
    expect(step("t3")).to be(true) # t2 is still sent whole
    cut!("t2")
    expect([step("t3"), step("t4"), step("t5")]).to eq([false, false, true])
  end

  it "asks about the result it would quote: another one, still whole, doesn't count" do
    step("t1", "other.rb")
    step("t2")
    step("t3")
    cut!("t2", "t3")
    expect(step("t4")).to be(false)
  end

  it "denies while an edit only waits: a staged forget is still sent whole" do
    step("t1")
    step("t2")
    request = Samagotchi::LLMContextBatch::Request.new(ops: [Samagotchi::LLMContextBatch::Op.new(kind: :forget, refs: %w[t1 t2])], note: "done")
    Samagotchi::LLMContextBatch.call(conversation, request, actor: "agent")
    expect(step("t3")).to be(true)
  end

  it "denies as before when the conversation can't be read (a participant's turn)" do
    step("t1")
    step("t2")
    cut!("t1", "t2")
    guard.set(turn_author: { id: "p1", name: "Alice", role: "participant" })
    expect(step("t3")).to be(true)
  end

  context "with mode: notify" do
    let(:settings) { { "mode" => "notify" } }

    it "warns only about a result the model still has" do
      step("t1")
      step("t2")
      cut!("t1", "t2")
      step("t3")
      expect(guard.notices).to be_empty
    end
  end
end
