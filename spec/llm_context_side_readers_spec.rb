# frozen_string_literal: true

require "json"
require "tmpdir"
require "fileutils"
require "spec_helper"
require "samagotchi/engine"
require "samagotchi/hooks"
require "samagotchi/kernel_loop"
require "samagotchi/session"
require "samagotchi/llm/chat_loop"
require "samagotchi/llm_context_batch"
require "samagotchi/objectives_record"
require "samagotchi/context_candidates"
require "samagotchi/session_chain/carry_facts"
require "samagotchi/plugin/context"
require "samagotchi/broadcast/scope_card"
require "samagotchi/broadcast/recipients"
require "samagotchi/turn_excerpts"
require "samagotchi/follow_ups"
require "samagotchi/guard_blocks"
require "samagotchi/saved_turns"
require "support/thinking_off"
require "support/test_backend"
require_relative "support/fake_chat_adapter"
require_relative "support/edit_cases"

# messages-edit P2b, the promise (design 13): what you or a plugin hid or
# masked is in no later request to a model and in no hook's messages. One
# session with a masked message, a dropped answer and a dropped step, each
# with its own marker (the answer's in its thinking, saved blocks and display
# too; the step's in its command and its output); each reader of the side
# requests runs on it. The list is the ten places of the plan's P2b and what came after; a new
# reader is a review point (docs/internals/llm-context-forget.md).
RSpec.describe "Hidden and masked text and the side requests" do
  include_context "thinking off"

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  let(:user_mark) { "MARK-USER-7f3" }
  let(:answer_mark) { "MARK-ANSWER-9a1" }
  let(:step_mark) { "MARK-STEP-2c4" }
  let(:marks) { [user_mark, answer_mark, step_mark] }
  let(:items) do
    [[:system, "You are chi."],
     [:user, "Find the config."],
     [:step, "t1", "execute", { "command" => "ls lib" }, "config.rb", "Let me look."],
     [:step, "t2", "execute", { "command" => "cat .env # #{step_mark}" }, "KEY=#{step_mark}", ""],
     [:answer, "Config: #{answer_mark}"],
     [:user, "My key is #{user_mark}: where is it validated?"],
     [:step, "t3", "execute", { "command" => "grep -n validate lib" }, "lib/config.rb:9", ""],
     [:answer, "In lib/config.rb:9."]]
  end

  # The three edits on +conversation+, saved as their callers save them.
  def hide!(conversation)
    answer = conversation.index { |entry| entry[:content].to_s.include?(answer_mark) }
    conversation[answer] = conversation[answer].merge(display: "Shown #{answer_mark}", thinking: "I saw #{answer_mark}",
                                                      anthropic_content: [{ "type" => "text", "text" => answer_mark }])
    question = conversation.index { |entry| entry[:content].to_s.include?(user_mark) }
    edit(conversation, :replace, ref(conversation, question), actor: "plugin:redact", note: "API key",
                                                              text: "My key is [redacted]: where is it validated?")
    edit(conversation, :drop, ref(conversation, answer), actor: "user", note: "old answer")
    edit(conversation, :drop, "step:t2", actor: "plugin:loop-guard", note: "secret read")
    conversation
  end

  def edit(conversation, kind, refs, actor:, note:, text: nil)
    request = Samagotchi::LLMContextBatch::Request.new(
      ops: [Samagotchi::LLMContextBatch::Op.new(kind: kind, refs: Array(refs), text: text)], note: note
    )
    result = Samagotchi::LLMContextBatch.call(conversation, request, actor: actor, now: "2026-12-15T10:00:00.000Z")
    raise "refused: #{result.refused}" unless result.refused.empty?
  end

  def ref(conversation, index) = Samagotchi::LLMContextRefs.entry_ref(conversation, index)

  def chat = hide!(EditCases.chat_entries(items, thinking: true))

  def expect_no_marks(value)
    text = value.is_a?(String) ? value : JSON.generate(value)
    marks.each { |mark| expect(text).not_to include(mark) }
  end

  describe "in the Engine" do
    let(:client) { test_client }
    let(:backend) { test_backend }
    let(:engine) { test_engine(backend, client: client) }
    let(:session) do
      Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: Dir.pwd)
                         .tap { |s| s.messages = chat }
    end

    before { allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("") }

    it "1. a plugin's ctx.messages (the fork's, /btw's and the late context judge's source)" do
      engine.instance_variable_set(:@session, session)
      messages = engine.send(:plugin_messages)

      expect_no_marks(messages)
      expect(messages.size).to eq(session.messages.size - 1) # the system head only
    end

    it "2. the hooks' messages (before_turn, after_turn)" do
      allow(backend).to receive(:complete) do |messages:, **|
        Samagotchi::LLM::ModelResult.new(text: "fine", conversation: messages + [{ role: "model", content: "fine" }],
                                         exhausted: false, pending_tool_calls: false, tool_activity: [])
      end
      seen = []
      engine.register_hook(:before_turn) { |e| seen << e[:messages] }
      engine.register_hook(:after_turn) { |e| seen << e[:messages] }

      engine.run_turn(session, "hi")

      expect(seen.size).to eq(2)
      expect_no_marks(seen)
      expect(JSON.generate(session.messages)).to include(user_mark, answer_mark, step_mark)
    end

    it "3. the recap's input" do
      engine.instance_variable_set(:@session, session)
      json = engine.messages_json_for_recap

      expect_no_marks(json)
      expect(JSON.parse(json).size).to eq(session.messages.size)
    end

    it "8. block fix: the request leaves them out, and a hidden answer is refused" do
      tmpdir = Dir.mktmpdir("side-block-fix-")
      asks = []
      side = instance_double(Samagotchi::IdleClient)
      allow(side).to receive(:ask) do |request, **|
        asks << request
        Samagotchi::IdleClient::Summary.new(text: "```mermaid\ngraph TD\n  A-->B\n```", model: "m")
      end
      allow(Samagotchi::IdleClient).to receive(:for).and_return(side)
      engine.session_state_dir = tmpdir
      engine.interface = :worker
      bad = "graph TD\n  A--B\n"
      messages = chat
      messages[1] = messages[1].merge(turn_id: "u1")
      question = messages.index { |entry| entry[:content].to_s.include?(user_mark) }
      messages[question] = messages[question].merge(turn_id: "u2")
      messages[-1] = messages[-1].merge(content: "Here:\n\n```mermaid\n#{bad}```\n", anthropic_content: nil)
      answer = messages.index { |entry| entry[:content].to_s.include?(answer_mark) }
      messages[answer] = messages[answer].merge(content: "Old:\n\n```mermaid\n#{bad}```\n#{answer_mark}")
      session.messages = messages
      engine.session = session

      expect(engine.fix_block(turn_id: "u1", lang: "mermaid", source: bad, reason: "Parse error"))
        .to eq([409, { error: "answer_not_sent", detail: Samagotchi::BlockFix::REFUSALS[:answer_not_sent] }])
      expect(engine.fix_block(turn_id: "u2", lang: "mermaid", source: bad, reason: "Parse error").first).to eq(202)
      eventually { expect(engine.block_fixes_running).to be_empty }
      expect(asks.size).to eq(1)
      expect_no_marks(asks)
    ensure
      FileUtils.rm_rf(tmpdir)
    end
  end

  it "2. the hooks' messages: after_generation in the native loop (and its prompt)" do
    client = test_client
    prompts = []
    allow(client).to receive(:complete) { |prompt, **| prompts << prompt; "fine" }
    registry = Samagotchi::Hooks::Registry.new
    seen = nil
    registry.register(:after_generation) { |e| seen = e[:messages] }
    native = hide!(EditCases.native_entries(items, :gemma4))

    Samagotchi::KernelLoop.new(client: client, services: Samagotchi::ToolHost::Services.none(hooks: registry))
                          .run(native + [{ role: "user", content: "next" }])

    expect_no_marks(seen)
    expect_no_marks(prompts.join)
  end

  it "2. the hooks' messages: after_generation in the chat loop (and its request)" do
    registry = Samagotchi::Hooks::Registry.new
    seen = nil
    registry.register(:after_generation) { |e| seen = e[:messages] }
    tool_host = test_tool_host(hooks: registry)
    adapter = FakeChatAdapter.new(FakeChatAdapter.text("fine"))
    loop_ = test_chat_loop(tool_host, adapter: adapter, sleeper: ->(_) {})

    loop_.complete(messages: chat + [{ role: "user", content: "next" }], model_name: "m", max_iterations: 2,
                   context: run_context(settings: tool_host.turn_settings, tools: tool_host.tools))

    expect_no_marks(seen)
    expect_no_marks(adapter.requests.map { |request| request[:messages] })
  end

  it "4. the objectives checks' record (ObjectivesCheck, ObjectivesTrack)" do
    record = Samagotchi::ObjectivesRecord.record(chat)

    expect_no_marks(record)
    expect(record).to include("(dropped by the user: old answer)", "[redacted]")
  end

  it "5. the context judge's owner prompts" do
    messages = chat.map { |entry| entry[:role] == "user" ? entry.merge(turn_id: "u") : entry }
    texts = Samagotchi::ContextCandidates.owner_texts(messages)

    expect_no_marks(texts)
    expect(texts).to include("(edited by redact: API key)\nMy key is [redacted]: where is it validated?")
  end

  it "6. the continue note's last answer" do
    first_turn = chat.first(chat.index { |entry| entry[:content].to_s.include?(answer_mark) } + 1)
    last = Samagotchi::SessionChain::CarryFacts.last_answer(first_turn)

    expect(last).to eq("(dropped by the user: old answer)")
  end

  describe "with the session saved" do
    let(:tmpdir) { Dir.mktmpdir("side-readers-") }
    let(:session) do
      Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: tmpdir, test_run: false,
                                      messages: chat).tap do |s|
        s.project_root = tmpdir
        s.last_prompt = "My key is #{user_mark}: where is it validated?"
        s.save(state_dir: tmpdir)
      end
    end

    after { FileUtils.rm_rf(tmpdir) }

    it "7. another session's messages for a plugin (ctx.sessions.read: the knowledge bundle)" do
      host = Samagotchi::Plugin::Host.new(session_id: -> { session.id }, cwd: -> { tmpdir }, model_name: -> { "gemma4" },
                                          state_dir: -> { tmpdir })
      session.first_preview = Samagotchi::Session.preview_of("My key is #{user_mark}: where is it validated?")
      session.save(state_dir: tmpdir)
      read = Samagotchi::Plugin::Context.new(bundle: "b", label: "l", settings: {}, host: host).sessions.read(session.id)

      expect_no_marks(read[:messages])
      expect_no_marks(read[:title])
    end

    it "9. chi broadcast's card for its small model (its title, prompts and recent line, through Recipients)" do
      card = lambda do
        id = session.id
        recipient = Samagotchi::Broadcast::Recipients.list(state_dir: tmpdir, active_hours: 24, include_tests: true)
                                                     .find { |row| row.id == id }
        Samagotchi::Broadcast::ScopeCards.build(recipient, state_dir: tmpdir,
                                                           ticket: Samagotchi::Broadcast::Tags.ticket_regexp(nil))
      end

      expect_no_marks(card.call.to_s)
      expect(card.call.recent).to start_with("(edited by redact: API key)")
      expect(card.call.title).to include("(edited by redact: API")
      # A last prompt that matches no message as it is (framed, trimmed) is not sent either.
      session.last_prompt = "#{session.last_prompt}  "
      session.save(state_dir: tmpdir)
      expect_no_marks(card.call.to_s)
      # With no last prompt the title is the first preview: a hidden first prompt is not sent.
      session.last_prompt = nil
      session.first_preview = Samagotchi::Session.preview_of("My key is #{user_mark}: where is it validated?")
      session.save(state_dir: tmpdir)
      expect_no_marks(card.call.to_s)
    end
  end

  it "10. turn excerpts: a run dropped from a result with images, read from the file's string keys" do
    native = EditCases.native_entries(EditCases.batch_history, :gemma4)
    result = native.index { |entry| entry[:tool_ids] == %w[t2 t3] }
    native[result] = native[result].merge(content: "[read] A\n\n---\n\n[read] #{step_mark}", images: [{ path: "a.png" }, { path: "b.png" }],
                                          image_counts: [1, 1])
    edit(native, :drop, "t3", actor: "user", note: "secret")
    copy = Samagotchi::TurnExcerpts.side(JSON.parse(JSON.generate(native)))[result]

    expect(copy["content"]).to end_with(Samagotchi::LLMContextEdit::DROP_STUB)
    expect_no_marks(copy)
  end

  it "10. a page's turn excerpts (runtime.turn_excerpts), their text too" do
    Dir.mktmpdir("side-excerpts") do |tmp|
      with_env("XDG_STATE_HOME" => File.join(tmp, "state")) do
        id = "33333333-aaaa-4aaa-8aaa-000000000001"
        messages = JSON.parse(JSON.generate(chat))
        messages[1]["turn_id"] = "u1"
        messages[messages.index { |m| m["content"].to_s.include?(user_mark) }]["turn_id"] = "u2"
        dir = Samagotchi::SessionPaths.default_state_dir
        FileUtils.mkdir_p(File.join(dir, id))
        File.write(File.join(dir, "#{id}.json"), JSON.generate("id" => id, "messages" => messages))
        records = [{ "turn_id" => "u1", "iteration" => 1, "call_index" => 1, "tool" => "execute", "status" => "ok" },
                   { "turn_id" => "u1", "iteration" => 2, "call_index" => 1, "tool" => "execute", "status" => "error" }]
        File.write(File.join(dir, id, "analytics.json"),
                   JSON.generate("turn_records" => [{ "id" => "u1", "status" => "completed" },
                                                    { "id" => "u2", "status" => "completed" }],
                                 "tool_records" => records))

        result = Samagotchi::TurnExcerpts.read([[id, "u1"], [id, "u2"]], include_text: true)

        expect(result.excerpts.size).to eq(2)
        expect_no_marks(result.excerpts.map(&:to_h))
      end
    end
  end

  it "11. a page's follow-ups (runtime.follow_ups): the masked message and the dropped answer as the model reads them" do
    Dir.mktmpdir("side-follow-ups") do |tmp|
      with_env("XDG_STATE_HOME" => File.join(tmp, "state")) do
        id = "33333333-aaaa-4aaa-8aaa-000000000002"
        now = Time.now
        messages = JSON.parse(JSON.generate(chat))
        messages.each { |m| m["at"] = now.iso8601(3) if m["role"] == "user" }
        messages << { "role" => "user", "content" => "And who calls it?", "at" => now.iso8601(3) }
        dir = Samagotchi::SessionPaths.default_state_dir
        FileUtils.mkdir_p(File.join(dir, id))
        File.write(File.join(dir, "#{id}.json"),
                   JSON.generate("id" => id, "mode" => "assist", "model_name" => "m", "working_directory" => tmp,
                                 "created_at" => now.iso8601, "updated_at" => now.iso8601, "messages" => messages))

        result = Samagotchi::FollowUps.read(project: :all)

        expect(result.pairs.map(&:message)).to match([include("My key is [redacted]"), "And who calls it?"])
        expect_no_marks(result.to_h)
      end
    end
  end

  it "12. a page's guard blocks (runtime.guard_blocks), their text too: a block in the dropped step and one before it" do
    Dir.mktmpdir("side-guard-blocks") do |tmp|
      with_env("XDG_STATE_HOME" => File.join(tmp, "state")) do
        id = "33333333-aaaa-4aaa-8aaa-000000000003"
        now = Time.now
        messages = JSON.parse(JSON.generate(chat))
        %w[t1 t2 t3].each do |call|
          reply = messages.find { |m| m["tool_call_id"] == call }
          reply["content"] = "[execute] Error: denied by guardrail (bundle x): no #{call} #{step_mark if call == "t2"}"
        end
        dir = Samagotchi::SessionPaths.default_state_dir
        FileUtils.mkdir_p(File.join(dir, id))
        File.write(File.join(dir, "#{id}.json"),
                   JSON.generate("id" => id, "mode" => "assist", "model_name" => "m", "working_directory" => tmp,
                                 "created_at" => now.iso8601, "updated_at" => now.iso8601, "messages" => messages))

        result = Samagotchi::GuardBlocks.read(project: :all, include_text: true)

        expect(result.blocks.map(&:reason)).to eq([nil, nil, "no t3"])
        expect_no_marks(result.to_h)
      end
    end
  end

  it "13. a page's turns (runtime.turns), with their text: the masked message and the dropped answer as the model reads them, nothing of the dropped step" do
    Dir.mktmpdir("side-turns") do |tmp|
      with_env("XDG_STATE_HOME" => File.join(tmp, "state"), "XDG_CONFIG_HOME" => File.join(tmp, "config")) do
        id = "33333333-aaaa-4aaa-8aaa-000000000004"
        now = Time.now
        dir = Samagotchi::SessionPaths.default_state_dir
        FileUtils.mkdir_p(File.join(dir, id))
        File.write(File.join(dir, "#{id}.json"),
                   JSON.generate("id" => id, "mode" => "assist", "model_name" => "m", "working_directory" => tmp,
                                 "created_at" => now.iso8601, "updated_at" => now.iso8601, "messages" => JSON.parse(JSON.generate(chat))))

        turns = []
        Samagotchi::SavedTurns.read(project: :all, include_text: true) { |session| turns.concat(session.turns) }

        expect(turns.map(&:message)).to match(["Find the config.", include("My key is [redacted]")])
        expect(turns.map { |turn| turn.calls.map(&:result) }).to eq([["config.rb", nil], ["lib/config.rb:9"]])
        expect_no_marks([turns.map(&:inspect), turns.map { |turn| [turn.message, turn.answer, turn.calls.map { |call| [call.args, call.result] }] }])
      end
    end
  end
end
