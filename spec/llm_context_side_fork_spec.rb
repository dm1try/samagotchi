# frozen_string_literal: true

require "json"
require "tmpdir"
require "fileutils"
require "spec_helper"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/prompt"
require "samagotchi/model_profile"
require "samagotchi/llm/chat_loop"
require "samagotchi/llm/anthropic_messages"
require "samagotchi/llm_context_batch"
require "samagotchi/plugin/context"
require "samagotchi/bridge/turn_drawings"
require "support/test_backend"
require_relative "support/fake_chat_adapter"
require_relative "support/edit_cases"

# messages-edit P2b: a child forked from ctx.messages (Plugin::Sessions#fork)
# holds nothing you or a plugin hid or masked: not in its messages, not in
# its images, not in a carried drawing; and its first request is valid on
# the three request formats.
RSpec.describe "A fork from ctx.messages with hidden text" do
  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  let(:tmpdir) { Dir.mktmpdir("side-fork-") }
  let(:marks) { %w[MARK-USER-7f3 MARK-ANSWER-9a1 MARK-STEP-2c4] }
  let(:items) do
    [[:system, "You are chi."],
     [:user, "Hello."],
     [:answer, "Hi."],
     [:user, "Find the config."],
     [:step, "t1", "execute", { "command" => "ls lib" }, "config.rb", "Let me look."],
     [:step, "t2", "execute", { "command" => "cat .env # MARK-STEP-2c4" }, "KEY=MARK-STEP-2c4", ""],
     [:answer, "Config: MARK-ANSWER-9a1"],
     [:user, "My key is MARK-USER-7f3: where is it validated?"],
     [:step, "t3", "execute", { "command" => "grep -n validate lib" }, "lib/config.rb:9", ""],
     [:answer, "In lib/config.rb:9."]]
  end
  let(:drawings) { Samagotchi::Bridge::TurnDrawings }

  before { allow(Process).to receive(:spawn).and_return(12_345) }

  after { FileUtils.rm_rf(tmpdir) }

  def edit(conversation, kind, refs, actor:, note:, text: nil)
    request = Samagotchi::LLMContextBatch::Request.new(
      ops: [Samagotchi::LLMContextBatch::Op.new(kind: kind, refs: Array(refs), text: text)], note: note
    )
    result = Samagotchi::LLMContextBatch.call(conversation, request, actor: actor, now: "2026-12-15T10:00:00.000Z")
    raise "refused: #{result.refused}" unless result.refused.empty?
  end

  def index_of(conversation, text) = conversation.index { |entry| entry[:content].to_s.include?(text) }

  # The parent: three turns (u0 clean; u1 with the dropped step and the
  # dropped answer, its images and thinking; u2 with the masked message), each
  # with a saved drawing that shows its text.
  def parent_with(conversation)
    starts = { "u0" => 1, "u1" => 3, "u2" => index_of(conversation, "MARK-USER") }
    starts.each { |id, at| conversation[at] = conversation[at].merge(turn_id: id) }
    answer = index_of(conversation, "MARK-ANSWER")
    conversation[answer] = conversation[answer].merge(images: [{ path: "MARK-ANSWER-9a1.png" }], thinking: "MARK-ANSWER-9a1")
    edit(conversation, :replace, Samagotchi::LLMContextRefs.entry_ref(conversation, starts["u2"]), actor: "plugin:redact",
                                                                                                  note: "API key", text: "My key is [redacted]: where is it validated?")
    edit(conversation, :drop, Samagotchi::LLMContextRefs.entry_ref(conversation, answer), actor: "user", note: "old answer")
    edit(conversation, :drop, "step:t2", actor: "plugin:loop-guard", note: "secret read")
    parent = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: tmpdir)
    parent.messages = conversation
    parent.save(state_dir: tmpdir)
    ends = [starts["u1"], starts["u2"], conversation.size]
    lines = starts.keys.each_with_index.map do |id, n|
      from = starts[id]
      to = ends[n]
      text = conversation[from...to].map { |entry| entry[:content] }.join(" ")
      drawings::Line.new(v: 1, turn_id: id, kind: "completed", from: from, to: to,
                         from_digest: drawings.digest(conversation[from]), to_digest: drawings.digest(conversation[to - 1]),
                         drawing: { "prompt" => text, "turn_id" => id, "parts" => [] }, end: { "type" => "turn_completed", "turn_id" => id })
    end
    dir = Samagotchi::Session.session_dir(parent.id, state_dir: tmpdir)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, drawings::FILE), lines.map { |line| "#{JSON.generate(line.to_h)}\n" }.join)
    parent
  end

  # The child forked from the parent's ctx.messages, and its drawings file's text.
  def fork_of(parent)
    engine = Samagotchi::Engine.new(client: test_client)
    engine.instance_variable_set(:@session, parent)
    seed = engine.send(:plugin_messages)
    host = Samagotchi::Plugin::Host.new(session_id: -> { parent.id }, cwd: -> { tmpdir }, model_name: -> { "gemma4" },
                                        state_dir: -> { tmpdir })
    id = Samagotchi::Plugin::Context.new(bundle: "b", label: "l", settings: {}, host: host).sessions.fork(messages: seed)
    child = Samagotchi::Session.load(id, state_dir: tmpdir)
    file = File.join(Samagotchi::Session.session_dir(id, state_dir: tmpdir), drawings::FILE)
    [child, File.exist?(file) ? File.read(file) : ""]
  end

  def expect_no_marks(value)
    text = value.is_a?(String) ? value : JSON.generate(value)
    marks.each { |mark| expect(text).not_to include(mark) }
  end

  it "holds no hidden text in its messages or drawings, carries the clean turn's drawing, and has no marks" do
    child, drawn = fork_of(parent_with(EditCases.chat_entries(items, thinking: true)))

    expect_no_marks(child.messages)
    expect_no_marks(drawn)
    expect(drawn.lines.map { |line| JSON.parse(line)["turn_id"] }).to eq(["u0"])
    expect(child.messages.size).to eq(items.size + 3 - 1 - 2) # entries; no system head; the dropped step's two gone
    expect(child.messages.none? { |entry| entry.key?(:hidden) || entry.key?(:left_out) }).to be(true)
  end

  it "carries no drawing of a turn whose only hidden part is an output inside it (its ends unchanged)" do
    conversation = EditCases.chat_entries([[:system, "You are chi."], [:user, "Hello."], [:answer, "Hi."],
                                           [:user, "Look."],
                                           [:step, "t1", "execute", { "command" => "env" }, "KEY=MARK-STEP-2c4", ""],
                                           [:answer, "Done."]])
    conversation[1] = conversation[1].merge(turn_id: "u0")
    conversation[3] = conversation[3].merge(turn_id: "u1")
    edit(conversation, :drop, "t1", actor: "user", note: "secret")
    parent = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: tmpdir)
    parent.messages = conversation
    parent.save(state_dir: tmpdir)
    lines = [["u0", 1, 3], ["u1", 3, conversation.size]].map do |id, from, to|
      text = conversation[from...to].map { |entry| entry[:content] }.join(" ")
      drawings::Line.new(v: 1, turn_id: id, kind: "completed", from: from, to: to,
                         from_digest: drawings.digest(conversation[from]), to_digest: drawings.digest(conversation[to - 1]),
                         drawing: { "prompt" => text, "turn_id" => id, "parts" => [] }, end: { "type" => "turn_completed", "turn_id" => id })
    end
    dir = Samagotchi::Session.session_dir(parent.id, state_dir: tmpdir)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, drawings::FILE), lines.map { |line| "#{JSON.generate(line.to_h)}\n" }.join)

    child, drawn = fork_of(parent)

    expect_no_marks(child.messages)
    expect(drawn.lines.map { |line| JSON.parse(line)["turn_id"] }).to eq(["u0"])
  end

  it "sends a valid first request on api: openai and api: anthropic" do
    child, = fork_of(parent_with(EditCases.chat_entries(items, thinking: true)))
    loop_ = test_chat_loop(strip: ->(text) { text.to_s }, adapter: FakeChatAdapter.new(FakeChatAdapter.text("x")))
    conversation = child.messages + [{ role: "user", content: "next" }]

    wire = loop_.wire_messages(conversation, reasoning: :all)
    expect_no_marks(wire)
    calls = wire.flat_map { |m| Array(m[:tool_calls]).map { |call| call[:id] } }
    expect(calls).to eq(wire.select { |m| m[:role] == "tool" }.map { |m| m[:tool_call_id] })
    adapter = Samagotchi::LLM::AnthropicMessages.new(base_url: "http://127.0.0.1:9", host_name: "msg", env: {}, retries: false)
    body = adapter.send(:request_body, wire, [], "claude-sonnet-5-5", { max_tokens: 1000 })
    expect_no_marks(body)
    roles = body[:messages].map { |m| m[:role] }
    expect(roles.first).to eq("user")
    expect(roles.each_cons(2).none? { |a, b| a == b }).to be(true)
  end

  it "sends a valid first native prompt" do
    child, = fork_of(parent_with(EditCases.native_entries(items, :gemma4)))
    prompt, = Samagotchi::Prompt.format_with_images(Samagotchi::LLMContextView.new.messages(child.messages + [{ role: "user", content: "next" }]),
                                                    profile: Samagotchi::ModelProfile.gemma4)

    expect_no_marks(prompt)
    expect(prompt).to include("call:execute{command:<|\"|>ls lib<|\"|>}", "(dropped by the user: old answer)")
  end

  it "keeps chi's cut with its whole text, beside what is hidden" do
    conversation = EditCases.chat_entries(items, thinking: true)
    EditCases.cut!(conversation, "t3" => "(removed by chi)")
    child, = fork_of(parent_with(conversation))
    cut = child.messages.find { |entry| entry[:tool_ids] == ["t3"] }

    expect_no_marks(child.messages)
    expect(cut[:content]).to eq("[execute] lib/config.rb:9")
    expect(Samagotchi::LLMContextEdit.on(cut)["t3"]).to have_attributes(kind: :cut, text: "(removed by chi)")
  end
end
