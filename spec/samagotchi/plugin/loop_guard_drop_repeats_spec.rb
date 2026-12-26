# frozen_string_literal: true

require "spec_helper"
require "samagotchi/testing/rspec"

# loop-guard's drop_repeats (messages-edit P5): a step whose call returned
# what an earlier same call did leaves what the model is sent through
# ctx.conversation (on), or is only logged (log, the default); the first
# call is kept, and so is a step that also holds another call. Here, not in
# the bundle's spec/, since it reads chi's own view of the conversation
# (LLMContextView, LLMContextEdit) and the log.
RSpec.describe "loop-guard's drop_repeats", :bundle do
  let(:logged) { [] }

  before do
    allow(Samagotchi::Log).to receive(:info).and_call_original
    allow(Samagotchi::Log).to receive(:info).with(:plugins, "loop_guard_drop", anything) { |*_a, **fields| logged << fields }
    require "samagotchi/prompt"
  end

  def plugin(settings = {}) = shipped_bundle("loop-guard", settings: settings)

  def entries(steps)
    list = [{ role: "system", content: "base" }, { role: "user", content: "find the config" }]
    steps.each do |calls|
      list << { role: "model", content: "", tool_calls: calls.map { |id, command, _| { id: "c#{id}", name: "execute", arguments: { "command" => command } } } }
      calls.each do |id, _command, output|
        list << { role: "tool_response", content: "[execute]\n#{output}", tool_call_id: "c#{id}", tool_ids: ["t#{id}"] }
      end
    end
    list
  end

  FIND = "find . -name config.yml"

  # One iteration's calls, as ToolRunner fires them: before_tool_call
  # through the Gate, then after_tool_call with the output's id.
  def step(bundle, iteration, calls)
    calls.each do |id, command, output|
      call = { name: "execute", content: command }
      verdict = bundle.tool_call(call, iteration: iteration)
      text = verdict.deny? ? "[execute] Error: #{verdict.deny_text}" : "[execute]\n#{output}"
      bundle.fire(:after_tool_call, tool: "execute", output: text, iteration: iteration, tool_id: "t#{id}")
    end
  end

  def sent(list) = Samagotchi::Prompt.sent(Samagotchi::LLMContextView.new(strategy: []).messages(list))

  def run(bundle, steps)
    bundle.set(conversation: entries(steps))
    bundle.fire(:before_turn, prompt: "find the config")
    steps.each_with_index { |calls, index| step(bundle, index + 1, calls) }
    bundle.fire(:before_generation)
  end

  it "drops the repeated call's step with drop_repeats: on, keeps the first, and the ✂ edit is the plugin's" do
    bundle = plugin("drop_repeats" => "on", "mode" => "notify")
    run(bundle, [[[1, FIND, "./config.yml"]], [[2, FIND, "./config.yml"]], [[3, FIND, "./config.yml"]], [[4, "ls", "a b"]]])

    texts = sent(bundle.conversation).map { |message| message[:content].to_s }
    expect(texts.count { |text| text.include?("./config.yml") }).to eq(1)
    expect(texts.join).to include("a b")
    edit = Samagotchi::LLMContextEdit.on(bundle.conversation[5])["t2"]
    expect(edit).to have_attributes(kind: :drop, by: "plugin:loop-guard",
                                    note: "a repeat of an earlier call, with the same result")
    expect(logged).to contain_exactly(include(mode: "on", refs: "step:t2,step:t3", stored: "step:t2,step:t3", mixed: 0))
    expect(logged.first[:batch]).to match(/\Ab[0-9a-f]{4}\z/)
  end

  it "only logs what it would drop by default (log), and changes nothing" do
    bundle = plugin
    run(bundle, [[[1, FIND, "./config.yml"]], [[2, FIND, "./config.yml"]], [[3, "ls", "a b"]]])

    expect(bundle.conversation.none? { |entry| entry[:edits] }).to be(true)
    expect(logged).to contain_exactly(include(mode: "log", refs: "step:t2", stored: "step:t2", batch: nil))
    expect(logged.first).to include(:freed_tokens, :tail_tokens)
  end

  it "keeps a step that also holds another call, and the first call of a new result" do
    bundle = plugin("drop_repeats" => "on", "mode" => "notify")
    run(bundle, [[[1, FIND, "./config.yml"]], [[2, FIND, "./config.yml"], [3, "ls", "a b"]], [[4, FIND, "./other.yml"]],
                 [[5, FIND, "./other.yml"]]])

    expect(logged).to contain_exactly(include(refs: "step:t5", stored: "step:t5", mixed: 1))
  end

  it "drops a step of several calls that all repeated, whole, and keeps a step where a repeat sits by a denied call" do
    bundle = plugin("drop_repeats" => "on")
    run(bundle, [[[1, FIND, "x"], [2, "ls", "a b"]], [[3, FIND, "x"], [4, "ls", "a b"]], [[5, "pwd", "/w"]],
                 [[6, "pwd", "/w"], [7, FIND, "x"]]])

    expect(logged).to contain_exactly(include(refs: "step:t3", stored: "step:t3", mixed: 1))
    texts = sent(bundle.conversation).map { |message| message[:content].to_s }
    expect(texts.count { |text| text.include?("a b") }).to eq(1)
    expect(texts.count { |text| text.include?("/w") }).to eq(2) # the pwd repeat stays, beside the denied find
  end

  it "keeps a denied call: its deny's advice is what the model reads next" do
    bundle = plugin("drop_repeats" => "on")
    run(bundle, [[[1, FIND, "x"]], [[2, FIND, "x"]], [[3, FIND, "x"]]])

    expect(logged).to contain_exactly(include(refs: "step:t2", stored: "step:t2"))
    denied = bundle.conversation.find { |entry| Array(entry[:tool_ids]).include?("t3") }
    expect(Samagotchi::LLMContextEdit.on(denied)).to be_empty
  end

  it "takes the first call after a file change for no repeat: it stays, the next one is dropped" do
    bundle = plugin("drop_repeats" => "on")
    bundle.set(conversation: entries([[[1, "ls", "a"]], [[2, "ls", "a"]], [[3, "(the edit)", "ok"]], [[4, "ls", "a"]], [[5, "ls", "a"]]]))
    bundle.fire(:before_turn, prompt: "x")
    [1, 2].each { |id| step(bundle, id, [[id, "ls", "a"]]) }
    edit = { name: "edit", path: "a.rb", old_text: "x", new_text: "y" }
    bundle.tool_call(edit, iteration: 3)
    bundle.fire(:after_tool_call, tool: "edit", output: "[edit]\nok", status: "ok", call: edit, iteration: 3, tool_id: "t3")
    [4, 5].each { |id| step(bundle, id, [[id, "ls", "a"]]) }
    bundle.fire(:before_generation)

    expect(logged).to contain_exactly(include(refs: "step:t2,step:t5", stored: "step:t2,step:t5", mixed: 0))
  end

  it "does nothing with drop_repeats: off, and logs once per new repeat" do
    off = plugin("drop_repeats" => "off")
    run(off, [[[1, FIND, "x"]], [[2, FIND, "x"]]])
    expect(logged).to be_empty

    bundle = plugin
    run(bundle, [[[1, FIND, "x"]], [[2, FIND, "x"]]])
    bundle.fire(:before_generation)
    expect(logged.size).to eq(1)
  end

  it "treats a YAML true as on and drops the repeated step" do
    bundle = plugin("drop_repeats" => true, "mode" => "notify")
    run(bundle, [[[1, FIND, "./config.yml"]], [[2, FIND, "./config.yml"]]])

    texts = sent(bundle.conversation).map { |message| message[:content].to_s }
    expect(texts.count { |text| text.include?("./config.yml") }).to eq(1)
    expect(logged).to contain_exactly(include(mode: "on", refs: "step:t2", stored: "step:t2"))
  end

  it "treats a YAML false as off and drops and logs nothing" do
    bundle = plugin("drop_repeats" => false)
    run(bundle, [[[1, FIND, "x"]], [[2, FIND, "x"]]])

    expect(bundle.conversation.none? { |entry| entry[:edits] }).to be(true)
    expect(logged).to be_empty
  end

  it "logs once and drops nothing for a missing value or junk" do
    [nil, "junk"].each do |value|
      logged.clear
      bundle = plugin("drop_repeats" => value)
      run(bundle, [[[1, FIND, "x"]], [[2, FIND, "x"]]])

      expect(bundle.conversation.none? { |entry| entry[:edits] }).to be(true)
      expect(logged).to contain_exactly(include(mode: "log", refs: "step:t2", stored: "step:t2"))
    end
  end

  it "drops nothing where chi refuses (a turn another person runs), and logs why" do
    bundle = plugin("drop_repeats" => "on")
    bundle.set(turn_author: "p:p_0123abcd")
    run(bundle, [[[1, FIND, "x"]], [[2, FIND, "x"]]])

    expect(bundle.conversation.none? { |entry| entry[:edits] }).to be(true)
    expect(logged).to contain_exactly(include(why: end_with("'s turn: a plugin changes nothing the model is sent in it")))
  end
end
