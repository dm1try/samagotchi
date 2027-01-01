# frozen_string_literal: true

require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/session_commands"
require "samagotchi/edits_command"
require "samagotchi/turn_flow"
require "tmpdir"
require_relative "support/fake_chat_adapter"
require_relative "support/test_backend"
require_relative "support/edit_cases"

# /edits (messages-edit P4a) through the real Engine and its
# ChatLoop: the list, a drop and a restore between turns (the next request is
# the first with them), the answer's cost words, and the sender check.
RSpec.describe Samagotchi::EditsCommand do
  around do |example|
    original = ENV["SAMAGOTCHI_DEFAULT_MODEL"]
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "gemma-4-e4b"
    Dir.mktmpdir("edits-engine") do |dir|
      @dir = dir
      example.run
    end
  ensure
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = original
  end

  let(:adapter) { FakeChatAdapter.new }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "gemma-4-e4b", working_directory: @dir) }
  let(:engine) { chat_engine(adapter) }
  let(:path) { File.join(@dir, "notes.txt") }
  let(:saved) { [] }
  let(:commands) do
    Samagotchi::SessionCommands.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine), default_model: nil,
                                    save: ->(session) { saved << session })
  end

  before do
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    File.write(path, "the original text\n")
    adapter.enqueue(FakeChatAdapter.tools(["c1", "read", { "path" => path }]), FakeChatAdapter.text("Read it: the original text."))
    engine.session = session
    run_turn("read notes.txt")
  end

  def run_turn(prompt) = engine.run_turn(session, prompt, on_event: ->(_e) {})

  def answer_ref
    index = session.messages.index { |entry| entry[:role].to_s == "model" && entry[:content].to_s.include?("Read it:") }
    Samagotchi::LLMContextRefs.entry_ref(session.messages, index)
  end

  it "lists no edits at first, with what the model gets and the hint" do
    result = commands.run("/edits")

    expect(result).to have_attributes(status: :ok, changed: [])
    expect(result.output).to match(/\Ano edits in force · the model gets \S+ of \S+ tokens\n/)
    expect(result.output).to include("/edits drop t57 stops sending an entry")
  end

  it "drops a step and an old answer from the next request, says the cost, lists the edit and restores it whole" do
    ref = answer_ref
    result = commands.run(%(/edits drop step:t1 #{ref} "dead end"), yours: true)

    expect(result).to have_attributes(status: :ok, changed: [:messages])
    batch = result.output[/\(b[0-9a-f]{4}\)/][1..-2]
    expect(result.output.lines.first).to eq("dropped 1 step and 1 answer (#{batch})\n")
    expect(result.output.lines.last).to match(/\AFrees about \S+ tokens\. The next turn reads what comes after the first change again \(about \S+ tokens\)\.\z/)
    expect(saved).to eq([session])

    listing = commands.run("/edits").output
    expect(listing).to start_with("1 edit in force · they free ~")
    expect(listing).to include("turn 1 · 1 edit · ~", "  #{batch}  the user     1 step, 1 answer", %(        "dead end"))

    adapter.enqueue(FakeChatAdapter.text("Ok."))
    run_turn("go on")
    sent = adapter.message_text
    expect(sent).not_to include("the original text")
    expect(sent).to include("(dropped by the user: dead end)")

    restored = commands.run("/edits restore #{batch}", yours: true)
    expect(restored.output.lines.first).to eq("restored #{batch}: 1 step and 1 answer are sent again\n")
    expect(restored.output.lines.last).to match(/\AThe next turn reads what comes after the first change again \(about \S+ tokens\)\.\z/)
    adapter.enqueue(FakeChatAdapter.text("Back."))
    run_turn("and now")
    expect(adapter.message_text).to include("the original text")
    expect(commands.run("/edits").output).to start_with("no edits in force")
  end

  it "refuses with a retry line when the conversation changed under the change, and loses nothing (R2-F4)" do
    late = { role: "user", kind: "note", content: "a late note" }
    allow(engine).to receive(:clone_messages).and_wrap_original do |original, messages|
      original.call(messages).tap { session.messages = session.messages + [late] }
    end

    result = commands.run("/edits drop step:t1", yours: true)

    expect(result).to have_attributes(status: :error, changed: [], output: Samagotchi::MessagesChanged::WORDS)
    expect(session.messages.last).to include(content: "a late note")
    expect(session.messages.none? { |entry| entry[:edits] }).to be(true)
    expect(saved).to be_empty
  end

  it "restores the whole edit from any ref it covers" do
    ref = answer_ref
    commands.run(%(/edits drop step:t1 #{ref}), yours: true)

    result = commands.run("/edits restore t1", yours: true)

    expect(result.output).to start_with("restored b")
    expect(session.messages.none? { |entry| entry[:edits] }).to be(true)
  end

  describe "chi's own cut" do
    before do
      adapter.enqueue(FakeChatAdapter.tools(["c2", "read", { "path" => path }]), FakeChatAdapter.text("Read it again."))
      run_turn("read it again")
      messages = engine.clone_messages(session.messages)
      EditCases.cut!(messages, "t1" => "(removed by chi: one)", "t2" => "(removed by chi: two)")
      session.messages = messages
    end

    def kinds = session.messages.flat_map { |entry| Samagotchi::LLMContextEdit.on(entry).values.map(&:kind) }

    it "is listed, and one output's id restores the whole cut" do
      expect(commands.run("/edits").output).to match(/^  b\h{4}  chi          2 outputs/)
      expect(commands.run("/edits restore t2", yours: true).output).to match(/\Arestored b\h{4}: 2 outputs are sent again$/)
      expect(kinds).to be_empty
    end

    it "comes back when a drop of a cut output is restored" do
      commands.run("/edits drop t2", yours: true)
      expect(kinds).to eq(%i[cut drop])
      commands.run("/edits restore t2", yours: true)
      expect(kinds).to eq(%i[cut cut])
    end

    it "is no op of the change route" do
      expect { described_class.request("ops" => [{ "op" => "cut", "refs" => ["t1"] }]) }.to raise_error(ArgumentError, /op: one of/)
    end
  end

  it "refuses a change that isn't the user's own, and runs nothing: an agent's way in is forget_outputs" do
    before = session.messages.map(&:dup)

    result = commands.run("/edits drop t1")

    expect(result).to have_attributes(status: :error, changed: [])
    expect(result.output).to eq(Samagotchi::LLMContextBatch::Refused.text(:agent_line))
    expect(session.messages).to eq(before)
    # The list is anyone's.
    expect(commands.run("/edits").status).to eq(:ok)
  end

  it "answers each refusal with the ref and its words, and changes nothing when every ref is refused" do
    commands.run("/edits drop t1", yours: true)

    result = commands.run("/edits drop t1 #9:0000", yours: true)

    expect(result).to have_attributes(status: :error, changed: [])
    expect(result.output).to eq("drop t1: already dropped\ndrop #9:0000: the conversation changed: list again")
  end

  it "applies a route's JSON (a replace of the user's message, as the user), its words marked" do
    index = session.messages.index { |entry| entry[:role].to_s == "user" }
    ref = Samagotchi::LLMContextRefs.entry_ref(session.messages, index)
    json = JSON.generate("ops" => [{ "op" => "replace", "refs" => [ref], "text" => "read [the file]" }], "note" => "masked")

    result = commands.run("/edits apply #{json}", yours: true)

    expect(result.output).to start_with("edited 1 message (b")
    adapter.enqueue(FakeChatAdapter.text("Ok."))
    run_turn("go on")
    expect(adapter.message_text).to include("(edited by the user: masked)\nread [the file]")
  end

  # messages-edit P4c: the page's "Don't send" quotes its note, which may start like (or be) a ref.
  it "reads a drop's quoted words as its note, never as refs" do
    request = described_class.line_request("drop", %(#5:ab12 "t41 was wrong"))
    expect(request.ops.first.refs).to eq(["#5:ab12"])
    expect(request.note).to eq("t41 was wrong")
    expect(described_class.line_request("drop", %(step:t9 "t41")).then { |r| [r.ops.first.refs, r.note] }).to eq([["step:t9"], "t41"])
    expect(described_class.line_request("drop", "t9 t10 dead end").then { |r| [r.ops.first.refs, r.note] }).to eq([%w[t9 t10], "dead end"])
    expect { described_class.line_request("drop", %("t9")) }.to raise_error(ArgumentError)
  end

  it "answers its usage for a line that isn't one" do
    expect(commands.run("/edits drop", yours: true).output).to eq(described_class::USAGE)
    expect(commands.run("/edits turn x").output).to eq(described_class::USAGE)
    expect(commands.run("/edits apply {", yours: true).output).to eq("not an edits request (not JSON)")
  end

  it "keeps its name the same as the catalog's" do
    expect(Samagotchi::SessionCommandCatalog::EDITS_COMMAND).to eq(described_class::NAME)
  end

  # What a TUI (and the web's list) reads of the entry: the list and one
  # turn's run at once mid-turn, a change waits for the turn's end; /help
  # names it with "show: mid-turn too".
  it "lists mid-turn at once and queues a change for the turn's end, as /help says" do
    registry = Samagotchi::SessionCommandCatalog.builtin_registry
    expect(registry.mid_turn("/edits")).to eq(:anytime)
    expect(registry.mid_turn("/edits turn 3")).to eq(:anytime)
    expect(registry.mid_turn("/edits drop t1")).to eq(:queue)
    expect(registry.mid_turn("/edits apply {\"ops\": []}")).to eq(:queue)
    # Only apply's JSON is kept out of sight (QueuedCommand.mint, previews, history).
    expect(registry.private_args?("/edits apply {\"ops\": []}")).to be(true)
    expect(["/edits", "/edits drop t1 noise", "/edits restore b1234", "/edits applyx"].map { |line| registry.private_args?(line) })
      .to all(be(false))
    expect(commands.run("/help").output).to match(%r{^  /edits\s+list the edits of what the model is sent; .*\(show: mid-turn too\)$})
  end
end
