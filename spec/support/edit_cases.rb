# frozen_string_literal: true

require "samagotchi/tool_response"
require "samagotchi/llm_context_edit"
require "samagotchi/llm_context_batch"
require "samagotchi/llm_context_refs"

# messages-edit P2: the histories and edits of P1's checks
# (~/.claude/plans/messages-edit-p1-report.md, its scripts' p1_cases.rb),
# built into chi's stored entry shapes, the edits saved through
# LLMContextBatch (as a caller saves them), and the sent form design 1
# asks of the view, built by hand (the expected request).
#
# An abstract item:
#   [:system, text] [:user, text] [:answer, text]
#   [:step, id, name, args, result, narration]   one model entry, one call
#   [:batch, [[id, name, args, result], ...], narration]  several calls
#
# The edits: drops: [{steps: [ids], note:, by:}] (every part left out, the
# note on the nearest earlier sent result of the turn; none: nothing);
# forgets: [{steps: [ids], note:}] (the first step keeps its call);
# stub_answers / stub_users: [{index:, note:, by:}] (one stub line).
module EditCases
  module_function

  GEMMA_Q = '<|"|>'
  PLUGIN = "plugin:loop-guard"

  def base_history
    [[:system, "You are chi, a test agent. Answer briefly."],
     [:user, "Find where the config is parsed."],
     [:step, "t1", "execute", { "command" => "ls lib" }, "config.rb\nengine.rb\nprompt.rb", "Let me look."],
     [:step, "t2", "read", { "path" => "lib/config.rb" }, "def parse(text)\n  YAML.safe_load(text)\nend", ""],
     [:step, "t3", "execute", { "command" => "grep -n parse lib/engine.rb" }, "12: Config.parse(raw)", ""],
     [:answer, "Config is parsed in lib/config.rb (Config.parse), called from lib/engine.rb:12."],
     [:user, "And where is it validated?"],
     [:step, "t4", "execute", { "command" => "grep -n validate lib" }, "lib/config.rb:9: def validate", ""],
     [:answer, "In lib/config.rb:9, Config#validate."]]
  end

  def running_history
    [[:system, "You are chi, a test agent. Answer briefly."],
     [:user, "Count the Ruby files."],
     [:step, "t1", "execute", { "command" => "ls" }, "lib\nspec", ""],
     [:step, "t2", "execute", { "command" => "ls lib" }, "a.rb\nb.rb", ""],
     [:step, "t3", "execute", { "command" => "ls spec" }, "a_spec.rb", ""]]
  end

  def stopped_history
    [[:system, "You are chi, a test agent. Answer briefly."],
     [:user, "Run the build."],
     [:step, "t1", "execute", { "command" => "make" }, "Error: no rule", ""],
     [:step, "t2", "execute", { "command" => "make all" }, "Error: no rule", ""],
     [:user, "Never mind. What is 2+2?"]]
  end

  def batch_history
    [[:system, "s"], [:user, "u"], [:step, "t1", "execute", { "command" => "ls" }, "a b", ""],
     [:batch, [["t2", "read", { "path" => "a" }, "A"], ["t3", "read", { "path" => "b" }, "B"]], "Reading both."],
     [:answer, "done"]]
  end

  # name => [history, edits]: P1's cases without its forgets (the forget
  # layer shows ids on every output, checked on their own).
  def cases
    {
      "C0 baseline" => [base_history, {}],
      "C1 drop middle step t2 (note on t1)" => [base_history, { drops: [{ steps: ["t2"], note: "repeated read" }] }],
      "C2 drop first step t1 (nothing)" => [base_history, { drops: [{ steps: ["t1"], note: "noise" }] }],
      "C3 drop last step t3 before the answer" => [base_history, { drops: [{ steps: ["t3"], note: "noise" }] }],
      "C4 drop every step of turn 1" => [base_history, { drops: [{ steps: %w[t1 t2 t3], note: "all noise" }] }],
      "C5 stopped turn, all its steps (user then user)" => [stopped_history, { drops: [{ steps: %w[t1 t2], note: "failed make" }] }],
      "C7 stub the turn-1 answer" => [base_history, { stub_answers: [{ index: 5, note: "old answer" }] }],
      "C8 stub the turn-2 user message" => [base_history, { stub_users: [{ index: 6, note: "had a key" }] }],
      "C9 running turn, drop middle t2" => [running_history, { drops: [{ steps: ["t2"], note: "dup" }] }],
      "C10 running turn, drop the last step t3" => [running_history, { drops: [{ steps: ["t3"], note: "dup" }] }],
      "C11 running turn, drop all steps" => [running_history, { drops: [{ steps: %w[t1 t2 t3], note: "dup" }] }],
      "C12 two drops side by side (two lines on t1)" => [base_history, { drops: [{ steps: ["t2"], note: "first" },
                                                                                 { steps: ["t3"], note: "second", by: "user" }] }],
      "C14 batch step (two calls) dropped whole" => [batch_history, { drops: [{ steps: %w[t2 t3], note: "dup reads" }] }]
    }
  end

  def turn_of(items, index) = items[0..index].count { |item| item[0] == :user }

  def step_ids(item)
    case item[0]
    when :step then [item[1]]
    when :batch then item[1].map(&:first)
    else []
    end
  end

  # The sent abstract list design 1 asks for (left-out items gone, note lines added).
  def expected(items, drops: [], stub_answers: [], stub_users: [])
    items = Marshal.load(Marshal.dump(items))
    skip = Array.new(items.size, false)
    extra = Hash.new { |hash, key| hash[key] = [] }
    drops.each do |drop|
      idx = items.each_index.select { |i| step_ids(items[i]).intersect?(drop[:steps]) }
      idx.each { |i| skip[i] = true }
      turn = turn_of(items, idx.min)
      before = (0...idx.min).to_a.reverse.find do |i|
        %i[step batch].include?(items[i][0]) && !skip[i] && turn_of(items, i) == turn
      end
      extra[before] << Samagotchi::LLMContextEdit.steps_line(drop[:by] || PLUGIN, drop[:note], idx.size) if before
    end
    stub_answers.each { |s| items[s[:index]][1] = Samagotchi::LLMContextEdit.marked(:dropped, s[:by] || PLUGIN, s[:note]) }
    stub_users.each { |s| items[s[:index]][1] = Samagotchi::LLMContextEdit.marked(:dropped, s[:by] || "user", s[:note]) }
    extra.each do |i, lines|
      item = items[i]
      if item[0] == :step
        item[4] = ([item[4]] + lines).join("\n")
      else
        item[1][-1][3] = ([item[1][-1][3]] + lines).join("\n")
      end
    end
    items.each_index.reject { |i| skip[i] }.map { |i| items[i] }
  end

  # The edits saved on +conversation+ (built from +items+) through
  # LLMContextBatch: drops by step ref (one call each, a millisecond apart),
  # whole-entry stubs by entry ref.
  def edit!(conversation, items, drops: [], forgets: [], stub_answers: [], stub_users: [])
    drops.each_with_index do |drop, n|
      request = Samagotchi::LLMContextBatch::Request.new(
        ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: drop[:steps].map { |id| "step:#{id}" }.uniq)],
        note: drop[:note]
      )
      result = Samagotchi::LLMContextBatch.call(conversation, request, actor: drop[:by] || PLUGIN,
                                                                       now: format("2026-12-15T10:00:00.%03dZ", n))
      raise "refused: #{result.refused}" unless result.refused.empty?
    end
    forgets.each do |forget|
      request = Samagotchi::LLMContextBatch::Request.new(
        ops: [Samagotchi::LLMContextBatch::Op.new(kind: :forget, refs: forget[:steps].map { |id| "step:#{id}" })],
        note: forget[:note]
      )
      result = Samagotchi::LLMContextBatch.call(conversation, request, actor: "model", now: "2026-12-15T09:00:00.000Z")
      raise "refused: #{result.refused}" unless result.refused.empty?

      applied!(conversation)
    end
    (stub_answers.map { |s| [s, PLUGIN] } + stub_users.map { |s| [s, "user"] }).each do |stub, by|
      index = entry_index(conversation, items[stub[:index]][1])
      ref = Samagotchi::LLMContextRefs.entry_ref(conversation, index)
      request = Samagotchi::LLMContextBatch::Request.new(
        ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: [ref])], note: stub[:note]
      )
      result = Samagotchi::LLMContextBatch.call(conversation, request, actor: stub[:by] || by)
      raise "refused: #{result.refused}" unless result.refused.empty?
    end
    conversation
  end

  # chi's own cut (LLMContextCut) of +texts+' outputs: {id => what the model reads instead}.
  def cut!(conversation, texts)
    op = Samagotchi::LLMContextBatch::Op.new(kind: :cut, refs: texts.keys, texts: texts)
    Samagotchi::LLMContextBatch.call(conversation, Samagotchi::LLMContextBatch::Request.new(ops: [op], note: ""), actor: "chi")
  end

  # Every staged edit marked applied (as the apply rule saves them).
  def applied!(conversation)
    conversation.each do |entry|
      Samagotchi::LLMContextEdit.on(entry).each_value do |edit|
        Samagotchi::LLMContextEdit.store(entry, edit.with(applied_at: "2026-12-15T09:00:01.000Z")) unless edit.applied?
      end
    end
  end

  def entry_index(conversation, text) = conversation.index { |entry| entry[:content] == text }

  # --- native entries (KernelLoop shapes) ---
  def gemma_call(name, args)
    "<|tool_call>call:#{name}{#{args.map { |k, v| "#{k}:#{GEMMA_Q}#{v}#{GEMMA_Q}" }.join(",")}}<tool_call|>"
  end

  def qwen_call(name, args)
    params = args.map { |k, v| "<parameter=#{k}>\n#{v}\n</parameter>" }.join("\n")
    "<tool_call>\n<function=#{name}>\n#{params}\n</function>\n</tool_call>"
  end

  def native_entries(items, profile)
    call = profile == :gemma4 ? method(:gemma_call) : method(:qwen_call)
    items.flat_map do |item|
      case item[0]
      when :system then [{ role: "system", content: item[1] }]
      when :user then [{ role: "user", content: item[1] }]
      when :answer then [{ role: "model", content: item[1] }]
      when :step
        _, id, name, args, result, narration = item
        [{ role: "model", content: "#{narration}#{call.call(name, args)}" },
         { role: "tool_response", content: "[#{name}] #{result}", tool_ids: [id] }]
      when :batch
        calls = item[1]
        [{ role: "model", content: item[2].to_s + calls.map { |_, n, a, _| call.call(n, a) }.join },
         { role: "tool_response", content: calls.map { |_, n, _, r| "[#{n}] #{r}" }.join(Samagotchi::ToolResponse::SEPARATOR),
           tool_ids: calls.map(&:first) }]
      end
    end
  end

  # --- chat entries (ChatLoop shapes); +thinking+: thinking and saved
  # blocks with a fake signature on every model entry ---
  def chat_entries(items, thinking: false)
    items.each_with_index.flat_map do |item, i|
      case item[0]
      when :system then [{ role: "system", content: item[1] }]
      when :user then [{ role: "user", content: item[1] }]
      when :answer
        entry = { role: "model", content: item[1] }
        [thinking ? with_blocks(entry, "ans#{i}", item[1], []) : entry]
      when :step
        _, id, name, args, result, narration = item
        calls = [{ id: id, name: name, arguments: args }]
        entry = { role: "model", content: narration, tool_calls: calls }
        entry = with_blocks(entry, id, narration, calls) if thinking
        [entry, { role: "tool_response", content: "[#{name}] #{result}", tool_call_id: id, tool_ids: [id] }]
      when :batch
        calls = item[1].map { |id, n, a, _| { id: id, name: n, arguments: a } }
        entry = { role: "model", content: item[2].to_s, tool_calls: calls }
        entry = with_blocks(entry, item[1][0][0], item[2].to_s, calls) if thinking
        [entry] + item[1].map { |id, n, _, r| { role: "tool_response", content: "[#{n}] #{r}", tool_call_id: id, tool_ids: [id] } }
      end
    end
  end

  def with_blocks(entry, key, text, calls)
    blocks = [{ "type" => "thinking", "thinking" => "thought #{key}", "signature" => "sig-#{key}" }]
    blocks << { "type" => "text", "text" => text } unless text.to_s.empty?
    calls.each { |c| blocks << { "type" => "tool_use", "id" => c[:id], "name" => c[:name], "input" => c[:arguments] } }
    entry.merge(thinking: "thought #{key}", anthropic_content: blocks)
  end
end
