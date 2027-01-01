# frozen_string_literal: true

require "spec_helper"
require "json"
require "samagotchi/prompt"
require "samagotchi/model_profile"
require "samagotchi/llm_context_view"
require "samagotchi/llm/chat_loop"
require "samagotchi/llm/anthropic_messages"
require_relative "support/test_kernel"
require_relative "support/fake_chat_adapter"
require_relative "support/edit_cases"
require "samagotchi/llm_context_forget"
require "samagotchi/llm_context_strategy"
require "samagotchi/tools/builtin_calls"

# messages-edit P2: edits on any entry on the three request formats (P1's
# checks, ~/.claude/plans/messages-edit-p1-report.md section 4). The edits
# are saved through LLMContextBatch; the view marks a left-out step and
# each formatter skips it (the native prompt before it reads neighbours'
# roles, the chat wire after the pairs, the reasoning boundary and
# last_calls are worked out).
RSpec.describe "LLM context edits on the request formats" do
  let(:view) { Samagotchi::LLMContextView.new }
  let(:tool_host) { test_tool_host }

  def edited(entries, items, edits) = EditCases.edit!(entries, items, **edits)

  describe "native prompt (Prompt.format_with_images on the view)" do
    %i[gemma4 qwen36].each do |name|
      it "#{name}: every case formats as the hand-built sent list (left-out steps gone, note lines on the result before)" do
        profile = Samagotchi::ModelProfile.normalize(name.to_s)
        EditCases.cases.each do |label, (history, edits)|
          stored = edited(EditCases.native_entries(history, name), history, edits)
          prompt, = Samagotchi::Prompt.format_with_images(view.messages(stored), profile: profile)
          sent = EditCases.native_entries(EditCases.expected(history, **edits.except(:forgets)), name)
          expected, = Samagotchi::Prompt.format_with_images(sent, profile: profile)

          expect(prompt).to eq(expected), label
        end
      end
    end

    it "gemma4: the note is inside t1's quoted value; a first step left out keeps the model opener (C2)" do
      profile = Samagotchi::ModelProfile.gemma4
      history = EditCases.base_history
      c1 = edited(EditCases.native_entries(history, :gemma4), history, drops: [{ steps: ["t2"], note: "repeated read" }])
      prompt, = Samagotchi::Prompt.format_with_images(view.messages(c1), profile: profile)
      expect(prompt).to include("prompt.rb\n(dropped by loop-guard: repeated read · 1 step after this result left out)<|\"|>}")
      expect(prompt).not_to include("YAML.safe_load")

      c2 = edited(EditCases.native_entries(history, :gemma4), history, drops: [{ steps: ["t1"], note: "noise" }])
      prompt, = Samagotchi::Prompt.format_with_images(view.messages(c2), profile: profile)
      expect(prompt).to include("<|turn>user\nFind where the config is parsed.<turn|>\n<|turn>model\n<|tool_call>call:read")
      expect(prompt).not_to include("noise")
    end

    it "a running turn whose steps are all left out ends on the user turn plus the cue, and the prefill follows it (C11)" do
      profile = Samagotchi::ModelProfile.qwen36
      history = EditCases.running_history
      stored = edited(EditCases.native_entries(history, :qwen36), history, drops: [{ steps: %w[t1 t2 t3], note: "dup" }])
      sent = view.messages(stored)

      expect(Samagotchi::Prompt.prefill_for(sent, Samagotchi::ModelProfile.gemma4, "X")).to eq("X")
      expect(Samagotchi::Prompt.prefill_for(stored, Samagotchi::ModelProfile.gemma4, "X")).to eq("")
      prompt, = Samagotchi::Prompt.format_with_images(sent, profile: profile)
      expect(prompt).to end_with("Count the Ruby files.<|im_end|>\n#{profile.assistant_prefix}")
    end

    it "a forget's first step keeps its call; its stub carries the note and how many steps are left out (C6)" do
      profile = Samagotchi::ModelProfile.gemma4
      history = EditCases.base_history
      stored = edited(EditCases.native_entries(history, :gemma4), history,
                      forgets: [{ steps: %w[t1 t2 t3], note: "found Config.parse in lib/config.rb" }])
      prompt, = Samagotchi::Prompt.format_with_images(Samagotchi::LLMContextView.new(strategy: [:forget]).messages(stored),
                                                      profile: profile)

      expect(prompt).to include("call:execute{command:<|\"|>ls lib<|\"|>}")
      expect(prompt).to include("(forgotten) found Config.parse in lib/config.rb [restore: t1] · 2 more steps left out")
      expect(prompt).not_to include("lib/config.rb<|\"|>}") # t2's call
      expect(prompt).not_to include("grep -n parse")
    end
  end

  # chi's cut shortens outputs only: every other byte of the request stays.
  describe "chi's cut" do
    let(:pointer) { "(removed by chi to save space)" }
    let(:history) { EditCases.batch_history }
    let(:short) do
      history.map do |item|
        item[0] == :batch ? [:batch, [item[1][0], [*item[1][1][0..2], pointer]], item[2]] : item
      end
    end

    it "is the same native prompt as a conversation that held the pointer" do
      %i[gemma4 qwen36].each do |name|
        profile = Samagotchi::ModelProfile.normalize(name.to_s)
        stored = EditCases.native_entries(history, name)
        EditCases.cut!(stored, "t3" => pointer)
        prompts = [view.messages(stored), EditCases.native_entries(short, name)].map do |entries|
          Samagotchi::Prompt.format_with_images(entries, profile: profile).first
        end
        expect(prompts.first).to eq(prompts.last), name.to_s
      end
    end

    it "is the same request on api: openai and api: anthropic, every call answered" do
      adapter = Samagotchi::LLM::AnthropicMessages.new(base_url: "http://127.0.0.1:9", host_name: "msg", env: {}, retries: false)
      [FakeChatAdapter.new(FakeChatAdapter.text("x")), adapter].each do |wire_adapter|
        loop_ = test_chat_loop(tool_host, strip: ->(text) { text.to_s }, adapter: wire_adapter)
        stored = EditCases.chat_entries(history, thinking: true)
        EditCases.cut!(stored, "t3" => pointer)
        wires = [stored, EditCases.chat_entries(short, thinking: true)].map { |entries| loop_.wire_messages(entries, reasoning: :all) }
        expect(wires.first).to eq(wires.last)
        bodies = wires.map { |wire| adapter.send(:request_body, wire, [], "claude-sonnet-5-5", { max_tokens: 1000 }) }
        expect(bodies.first).to eq(bodies.last)
        expect(anthropic_problems(bodies.first)).to eq([])
        expect(openai_problems(wires.first)).to eq([])
      end
    end
  end

  # Every tool message answers an open call of the assistant message
  # before it; no call or result goes as text.
  def openai_problems(wire)
    problems = []
    open_ids = []
    wire.each_with_index do |message, i|
      case message[:role]
      when "assistant"
        problems << "#{i}: calls left open #{open_ids}" unless open_ids.empty?
        open_ids = Array(message[:tool_calls]).map { |call| call[:id] }
        problems << "#{i}: call as text" if message[:content].to_s.include?("[tool call]")
      when "tool"
        problems << "#{i}: #{message[:tool_call_id]} answers no open call" unless open_ids.delete(message[:tool_call_id])
      else
        problems << "#{i}: calls #{open_ids} unanswered" unless open_ids.empty?
        problems << "#{i}: results as text" if message[:content].to_s.include?("[tool results]")
        open_ids = []
      end
    end
    problems
  end

  describe "api: openai (ChatLoop#wire_messages)" do
    let(:loop_) { test_chat_loop(tool_host, strip: ->(text) { text.to_s }, adapter: FakeChatAdapter.new(FakeChatAdapter.text("x"))) }

    it "every case keeps the pairs and the role order (C14 too)" do
      EditCases.cases.each do |label, (history, edits)|
        wire = loop_.wire_messages(edited(EditCases.chat_entries(history), history, edits), reasoning: :drop)
        expect(openai_problems(wire)).to eq([]), label
      end
      history = EditCases.batch_history
      wire = loop_.wire_messages(edited(EditCases.chat_entries(history), history,
                                        drops: [{ steps: %w[t2 t3], note: "dup reads" }]), reasoning: :drop)
      expect(wire.map { |m| m[:role] }).to eq(%w[system user assistant tool assistant])
      expect(wire[3][:content]).to end_with("(dropped by loop-guard: dup reads · 1 step after this result left out)")
    end

    it "a stubbed answer goes without its reasoning (H2)" do
      history = EditCases.base_history
      stored = edited(EditCases.chat_entries(history, thinking: true), history, stub_answers: [{ index: 5, note: "old answer" }])
      stub = loop_.wire_messages(stored, reasoning: :all).find { |m| m[:content].to_s.start_with?("(dropped by") }

      expect(stub).to eq(role: "assistant", content: "(dropped by loop-guard: old answer)")
    end

    it "a step with one part's edit missing falls back to the call plus its results as their edits say" do
      history = [[:system, "s"], [:user, "u"],
                 [:batch, [["t1", "read", { "path" => "a" }, "A"], ["t2", "execute", { "command" => "cat .env" }, "KEY=sk-123"]], ""],
                 [:answer, "done"]]
      stored = edited(EditCases.chat_entries(history), history, drops: [{ steps: %w[t1], note: "dup" }])
      # What a previous release can leave: one result's drop taken off (an undrop of one part).
      Samagotchi::LLMContextBatch.call(stored, Samagotchi::LLMContextBatch::Request.new(
        ops: [Samagotchi::LLMContextBatch::Op.new(kind: :restore, refs: ["t1"])], note: ""
      ), actor: "user")
      wire = loop_.wire_messages(stored, reasoning: :drop)

      expect(openai_problems(wire)).to eq([])
      expect(wire[2][:tool_calls].map { |call| call[:id] }).to eq(%w[t1 t2])
      expect(wire[3]).to include(tool_call_id: "t1", content: "[read] A")
      expect(wire[4]).to include(tool_call_id: "t2", content: "[execute] (dropped by loop-guard: dup)")
    end
  end

  def anthropic_problems(body)
    problems = []
    messages = body[:messages]
    problems << "first is #{messages[0][:role]}" unless messages[0][:role] == "user"
    messages.each_cons(2).with_index { |(a, b), i| problems << "#{i}: #{a[:role]} twice" if a[:role] == b[:role] }
    type = ->(block) { block[:type] || block["type"] }
    messages.each_with_index do |message, i|
      blocks = message[:content]
      if message[:role] == "assistant"
        uses = blocks.select { |b| type.call(b) == "tool_use" }.map { |b| b[:id] || b["id"] }
        thinking = blocks.each_index.select { |j| type.call(blocks[j]) == "thinking" }
        problems << "#{i}: thinking not first" if thinking.any? && thinking.first != 0
        following = messages[i + 1]
        results = following ? following[:content].select { |b| type.call(b) == "tool_result" }.map { |b| b[:tool_use_id] || b["tool_use_id"] } : []
        problems << "#{i}: tool_use without result" unless (uses - results).empty?
      else
        results = blocks.select { |b| type.call(b) == "tool_result" }.map { |b| b[:tool_use_id] || b["tool_use_id"] }
        before = i.positive? ? messages[i - 1][:content].select { |b| type.call(b) == "tool_use" }.map { |b| b[:id] || b["id"] } : []
        problems << "#{i}: tool_result without tool_use" unless (results - before).empty?
      end
    end
    problems
  end

  def signatures(body)
    body[:messages].flat_map { |m| m[:content] }.select { |b| (b["type"] || b[:type]) == "thinking" }.map { |b| b["signature"] }
  end

  describe "api: anthropic (wire_messages and AnthropicMessages#request_body)" do
    let(:adapter) { Samagotchi::LLM::AnthropicMessages.new(base_url: "http://127.0.0.1:9", host_name: "msg", env: {}, retries: false) }
    let(:loop_) { test_chat_loop(tool_host, strip: ->(text) { text.to_s }, adapter: adapter) }

    def body_of(wire) = adapter.send(:request_body, wire, [], "claude-sonnet-5-5", { max_tokens: 1000 })

    it "every case is a well-formed Messages body" do
      EditCases.cases.each do |label, (history, edits)|
        stored = edited(EditCases.chat_entries(history, thinking: true), history, edits)
        expect(anthropic_problems(body_of(loop_.wire_messages(stored, reasoning: :all)))).to eq([]), label
      end
    end

    it "keeps the reasoning boundary where it was: an earlier turn's left-out step moves no thinking (H1)" do
      history = EditCases.base_history
      stored = edited(EditCases.chat_entries(history, thinking: true), history, drops: [{ steps: ["t2"], note: "dup" }])
      since = stored.rindex { |entry| entry[:role] == "user" } + 1

      expect(signatures(body_of(loop_.wire_messages(stored, since: since, reasoning: :turn)))).to eq(%w[sig-t4 sig-ans8])
    end

    it "works last_calls out on the sent entries: a left-out last step leaves its thinking to the step before" do
      history = EditCases.running_history
      stored = edited(EditCases.chat_entries(history, thinking: true), history, drops: [{ steps: ["t3"], note: "dup" }])

      expect(signatures(body_of(loop_.wire_messages(stored, since: stored.size, reasoning: :turn)))).to eq(%w[sig-t2])
    end

    it "sends a stubbed answer as one text block, without its saved blocks or thinking (H2)" do
      history = EditCases.base_history
      stored = edited(EditCases.chat_entries(history, thinking: true), history, stub_answers: [{ index: 5, note: "old answer" }])
      body = body_of(loop_.wire_messages(stored, reasoning: :all))
      stub = body[:messages].find { |m| m[:role] == "assistant" && m[:content].to_s.include?("(dropped by") }

      expect(stub[:content]).to eq([{ type: "text", text: "(dropped by loop-guard: old answer)" }])
      expect(body.to_s).not_to include("Config is parsed")
    end

    it "keeps a find_tools result that loaded tools: stubbed, never left out" do
      entries = [{ role: "system", content: "s" }, { role: "user", content: "u" },
                 { role: "model", content: "", tool_calls: [{ id: "t1", name: "find_tools", arguments: { "query" => "x" } }] },
                 { role: "tool_response", tool_call_id: "t1", tool_ids: ["t1"], loaded: ["foo_tool"], content: "[find_tools] foo_tool: does x" },
                 { role: "model", content: "ok" }]
      EditCases.edit!(entries, [], drops: [{ steps: ["t1"], note: "dup" }])
      allow(adapter).to receive(:loads_tools?).and_return(true)
      wire = loop_.wire_messages(entries, reasoning: :drop)

      expect(wire.map { |m| m[:role] }).to eq(%w[system user assistant tool assistant])
      translated = Samagotchi::LLM::AnthropicWire.translate(wire, deferred: ["foo_tool"])
      expect(translated.messages[2].to_s).to include("tool_reference")
      expect(translated.messages[2].to_s).to include("(dropped by loop-guard: dup)")
    end
  end

  # R2-F2 (owner: option A): a dropped step whose result loaded tools keeps
  # its call (the safe form), but not its text, thinking or saved blocks.
  describe "a dropped step whose result loaded tools (the safe form)" do
    let(:adapter) { Samagotchi::LLM::AnthropicMessages.new(base_url: "http://127.0.0.1:9", host_name: "msg", env: {}, retries: false) }
    let(:loop_) { test_chat_loop(tool_host, strip: ->(text) { text.to_s }, adapter: adapter) }
    let(:secret) { "SECRET-NARRATION" }

    def find_step(id)
      blocks = [{ "type" => "thinking", "thinking" => "#{secret} thought", "signature" => "sig-#{id}" },
                { "type" => "text", "text" => "#{secret} let me look" },
                { "type" => "tool_use", "id" => id, "name" => "find_tools", "input" => { "query" => "x" } }]
      [{ role: "model", content: "#{secret} let me look", thinking: "#{secret} thought", anthropic_content: blocks,
         tool_calls: [{ id: id, name: "find_tools", arguments: { "query" => "x" } }] },
       { role: "tool_response", tool_call_id: id, tool_ids: [id], loaded: ["foo_tool"], content: "[find_tools] foo_tool: does x" }]
    end

    def body_of(wire) = adapter.send(:request_body, wire, [], "claude-sonnet-5-5", { max_tokens: 1000 })

    it "sends the step's call with a stub for its text, without its thinking or saved blocks" do
      entries = [{ role: "system", content: "s" }, { role: "user", content: "u" }, *find_step("t1"),
                 { role: "model", content: "ok" }, { role: "user", content: "next" }]
      EditCases.edit!(entries, [], drops: [{ steps: ["t1"], note: "dup" }])
      allow(adapter).to receive(:loads_tools?).and_return(true)

      wire = loop_.wire_messages(entries, reasoning: :all)
      step = wire.find { |m| m[:role] == "assistant" && m[:tool_calls] }

      expect(step[:tool_calls].map { |call| call[:id] }).to eq(["t1"])
      expect(step).not_to have_key(:anthropic_content)
      expect(step).not_to have_key(:reasoning_content)
      expect(wire.to_s).not_to include(secret)
      expect(step[:content].to_s).to include("(dropped by loop-guard: dup)")
      body = body_of(wire)
      expect(anthropic_problems(body)).to eq([])
      expect(body.to_s).not_to include(secret)
      side = Samagotchi::LLMContextView.side(entries)
      expect(side.map { |e| e[:content].to_s }.join).not_to include(secret)
      expect(side[2][:tool_calls].map { |call| call[:id] }).to eq(["t1"])
    end

    it "stubs a dropped step inside a resumed run, the run's last step keeping its thinking: a well-formed body" do
      later = { role: "model", content: "next", thinking: "t2 thought",
                anthropic_content: [{ "type" => "thinking", "thinking" => "t2 thought", "signature" => "sig-t2" },
                                    { "type" => "tool_use", "id" => "t2", "name" => "read", "input" => { "path" => "a" } }],
                tool_calls: [{ id: "t2", name: "read", arguments: { "path" => "a" } }] }
      entries = [{ role: "system", content: "s" }, { role: "user", content: "u" }, *find_step("t1"), later,
                 { role: "tool_response", tool_call_id: "t2", tool_ids: ["t2"], content: "[read] a" }]
      EditCases.edit!(entries, [], drops: [{ steps: ["t1"], note: "dup" }])

      body = body_of(loop_.wire_messages(entries, since: 2, reasoning: :turn))

      expect(signatures(body)).to eq(["sig-t2"])
      expect(anthropic_problems(body)).to eq([])
      expect(body.to_s).not_to include(secret)
    end

    it "keeps the conversation's last step as it is: a run stopped between steps needs its thinking back" do
      entries = [{ role: "system", content: "s" }, { role: "user", content: "u" }, *find_step("t1")]
      EditCases.edit!(entries, [], drops: [{ steps: ["t1"], note: "dup" }])

      body = body_of(loop_.wire_messages(entries, since: entries.size, reasoning: :turn))

      expect(signatures(body)).to eq(["sig-t1"])
      expect(anthropic_problems(body)).to eq([])
    end
  end

  describe "under the forget layer, on the chat wires (C6, C13)" do
    def forget_wire(adapter, stored)
      loop_ = test_chat_loop(tool_host, strip: ->(text) { text.to_s }, adapter: adapter)
      allow(loop_).to receive(:llm_context_view).and_return(Samagotchi::LLMContextView.new(strategy: [:forget]))
      loop_.wire_messages(stored, reasoning: :all)
    end

    let(:anthropic) { Samagotchi::LLM::AnthropicMessages.new(base_url: "http://127.0.0.1:9", host_name: "msg", env: {}, retries: false) }

    it "a forget of three steps keeps the first call with its stub, and the stub carries the count" do
      history = EditCases.base_history
      [FakeChatAdapter.new(FakeChatAdapter.text("x")), anthropic].each do |adapter|
        stored = edited(EditCases.chat_entries(history, thinking: true), history,
                        forgets: [{ steps: %w[t1 t2 t3], note: "found Config.parse" }])
        wire = forget_wire(adapter, stored)
        expect(openai_problems(wire)).to eq([])
        expect(wire.select { |m| m[:role] == "tool" }.map { |m| m[:tool_call_id] }).to eq(%w[t1 t4])
        expect(wire.find { |m| m[:tool_call_id] == "t1" }[:content])
          .to include("(forgotten) found Config.parse [restore: t1] · 2 more steps left out")
        next unless adapter.equal?(anthropic)

        body = adapter.send(:request_body, wire, [], "claude-sonnet-5-5", { max_tokens: 1000 })
        expect(anthropic_problems(body)).to eq([])
      end
    end

    it "the model's restore of the id the stub names brings every step back, the pairs whole (P3)" do
      history = EditCases.base_history
      resolved = Samagotchi::LLMContextStrategy::Resolved.new(layers: %i[stale forget], strategy: %i[stale forget],
                                                              source: :config, apply: :next_request, protect_steps: 1)
      [FakeChatAdapter.new(FakeChatAdapter.text("x")), anthropic].each do |adapter|
        stored = edited(EditCases.chat_entries(history, thinking: true), history,
                        forgets: [{ steps: %w[t1 t2 t3], note: "found Config.parse" }])
        turn = Samagotchi::LLMContextForget::Turn.new(conversation: stored, context: nil)
        call = Samagotchi::Tools::BuiltinCalls.build("forget_outputs", { "restore" => ["t1"] })
        Samagotchi::LLMContextForget.call(turn, call, llm_context: resolved, apply: -> {}, root: Dir.pwd,
                                                      now: "2026-12-15T10:00:00.000Z")
        wire = forget_wire(adapter, stored)
        expect(openai_problems(wire)).to eq([])
        expect(wire.select { |m| m[:role] == "tool" }.map { |m| m[:tool_call_id] }).to include("t1", "t2", "t3")
        expect(wire.map { |m| m[:content].to_s }.join).not_to include("(forgotten)")
        next unless adapter.equal?(anthropic)

        body = adapter.send(:request_body, wire, [], "claude-sonnet-5-5", { max_tokens: 1000 })
        expect(anthropic_problems(body)).to eq([])
      end
    end

    it "a dropped step's note line follows a forgotten result's stub (C13)" do
      history = EditCases.base_history
      [FakeChatAdapter.new(FakeChatAdapter.text("x")), anthropic].each do |adapter|
        stored = edited(EditCases.chat_entries(history, thinking: true), history,
                        forgets: [{ steps: ["t1"], note: "listing" }], drops: [{ steps: ["t2"], note: "dup" }])
        wire = forget_wire(adapter, stored)
        expect(openai_problems(wire)).to eq([])
        expect(wire.find { |m| m[:tool_call_id] == "t1" }[:content])
          .to match(/\A\[execute\] \[#t1\] \(forgotten\) listing \[restore: t1\]\n\(dropped by loop-guard: dup · 1 step after this result left out\)\z/)
        next unless adapter.equal?(anthropic)

        expect(anthropic_problems(adapter.send(:request_body, wire, [], "claude-sonnet-5-5", { max_tokens: 1000 }))).to eq([])
      end
    end
  end

  describe "other places a left-out step reaches" do
    it "a note line rides on a find_tools result that loaded tools, in its sibling text (check 11)" do
      entries = [{ role: "system", content: "s" }, { role: "user", content: "u" },
                 { role: "model", content: "", tool_calls: [{ id: "t1", name: "find_tools", arguments: { "query" => "x" } }] },
                 { role: "tool_response", tool_call_id: "t1", tool_ids: ["t1"], loaded: ["foo_tool"], content: "[find_tools] foo_tool: does x" },
                 { role: "model", content: "", tool_calls: [{ id: "t2", name: "execute", arguments: { "command" => "ls" } }] },
                 { role: "tool_response", tool_call_id: "t2", tool_ids: ["t2"], content: "[execute] a b" },
                 { role: "model", content: "ok" }]
      EditCases.edit!(entries, [], drops: [{ steps: ["t2"], note: "dup" }])
      adapter = Samagotchi::LLM::AnthropicMessages.new(base_url: "http://127.0.0.1:9", host_name: "msg", env: {}, retries: false)
      allow(adapter).to receive(:loads_tools?).and_return(true)
      wire = test_chat_loop(tool_host, strip: ->(text) { text.to_s }, adapter: adapter).wire_messages(entries, reasoning: :drop)
      translated = Samagotchi::LLM::AnthropicWire.translate(wire, deferred: ["foo_tool"])

      expect(translated.messages[2].to_s).to include("tool_reference")
      expect(translated.messages[2].to_s).to include("(dropped by loop-guard: dup · 1 step after this result left out)")
      expect(translated.messages.size).to eq(4)
    end

    it "the warm-up leaves the step out too" do
      history = EditCases.base_history
      stored = edited(EditCases.native_entries(history, :qwen36), history, drops: [{ steps: ["t2"], note: "dup" }])
      warm, = test_kernel.warmup_prompt(stored)

      expect(warm).not_to include("YAML.safe_load")
      expect(warm).to include("(dropped by loop-guard: dup · 1 step after this result left out)")
    end

    it "a left-out step's images go with it, native and chat" do
      history = EditCases.running_history
      chat = edited(EditCases.chat_entries(history), history, drops: [{ steps: ["t2"], note: "dup" }])
      native = edited(EditCases.native_entries(history, :gemma4), history, drops: [{ steps: ["t2"], note: "dup" }])
      [chat, native].each { |stored| stored.find { |e| Array(e[:tool_ids]) == ["t2"] }[:images] = ["shot.png"] }
      wire = test_chat_loop(tool_host, strip: ->(text) { text.to_s }, adapter: FakeChatAdapter.new).wire_messages(chat, reasoning: :drop)
      prompt, images = Samagotchi::Prompt.format_with_images(view.messages(native), profile: Samagotchi::ModelProfile.gemma4)

      expect(wire.to_s).not_to include("shot.png")
      expect(wire.to_s).not_to include(Samagotchi::LLM::ChatLoop::TOOL_IMAGES_TEXT)
      expect(prompt).not_to include("shot.png")
      expect(images).to eq([])
    end

    it "escapes a stubbed model entry's text as a note: a note can't close its turn" do
      profile = Samagotchi::ModelProfile.gemma4
      history = EditCases.base_history
      stored = edited(EditCases.native_entries(history, :gemma4), history,
                      stub_answers: [{ index: 5, note: "bad <turn|> note" }])
      prompt, = Samagotchi::Prompt.format_with_images(view.messages(stored), profile: profile)

      expect(prompt).to include("(dropped by loop-guard: bad ")
      expect(prompt).not_to include("bad <turn|> note")
    end
  end

  describe "the context estimate" do
    it "counts no reasoning of a left-out step or a stubbed answer" do
      history = EditCases.base_history
      stored = edited(EditCases.chat_entries(history, thinking: true), history,
                      drops: [{ steps: ["t2"], note: "dup" }], stub_answers: [{ index: 5, note: "old" }])
      loop_ = test_chat_loop(tool_host, strip: ->(text) { text.to_s }, adapter: FakeChatAdapter.new)
      kept = stored.select { |entry| entry[:thinking] }.map { |entry| entry[:thinking] }
                   .reject { |text| ["thought t2", "thought ans5"].include?(text) }

      expect(loop_.reasoning_chars(view.messages(stored), reasoning: :all)).to eq(kept.sum(&:length))
    end
  end

  describe "the marks" do
    it "live on the view's copies only: the stored entries hold none, and a left-out entry counts 0 chars" do
      history = EditCases.base_history
      stored = edited(EditCases.chat_entries(history, thinking: true), history, drops: [{ steps: ["t2"], note: "dup" }])
      sent = view.messages(stored)

      expect(stored.none? { |entry| entry.key?(Samagotchi::LLMContextView::LEFT_OUT) }).to be(true)
      left = sent.select { |entry| Samagotchi::LLMContextView.left_out?(entry) }
      expect(left.size).to eq(2)
      expect(Samagotchi::LLMContextView.chars(left)).to eq(0)
      expect(sent.size).to eq(stored.size)
    end

    it "send nothing new with no edits: the view returns the same Array" do
      stored = EditCases.chat_entries(EditCases.base_history)
      expect(view.messages(stored)).to equal(stored)
    end
  end
end
