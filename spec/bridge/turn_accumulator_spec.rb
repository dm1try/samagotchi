# frozen_string_literal: true

require "json"
require "samagotchi/bridge/turn_accumulator"
require "samagotchi/task_transcript"

RSpec.describe Samagotchi::Bridge::TurnAccumulator do
  # Monotonic seconds, moved by the examples that time a tool call.
  subject(:acc) { described_class.new(clock: -> { clock[0] }) }

  let(:clock) { [100.0] }

  def feed(*events)
    events.each do |event|
      @seq = (@seq || 0) + 1
      acc.call(event.merge(event_seq: @seq))
    end
  end

  it "names the running turn's id (nil for a start that named none), nil between turns" do
    expect(acc.running_turn_id).to be_nil
    feed({ type: :turn_started, prompt: "p", turn_id: "t1" })
    expect(acc.running_turn_id).to eq(turn_id: "t1")
    feed({ type: :turn_completed, turn_id: "t1" }, { type: :turn_started, prompt: "q" })
    expect(acc.running_turn_id).to eq(turn_id: nil)
  end

  it "drops a restarted step's streamed thinking and text (a dropped stream asked again), keeping earlier steps" do
    feed(
      { type: :turn_started, session_id: "s", prompt: "hi" },
      { type: :generation_started, iteration: 1 },
      { type: :generation_chunk, iteration: 1, thinking: "a", text: "Done" },
      { type: :generation_started, iteration: 2 },
      { type: :generation_chunk, iteration: 2, thinking: "half", text: "half an ans" },
      { type: :generation_retrying, iteration: 2, attempt: 1, restarted: true },
      { type: :generation_chunk, iteration: 2, thinking: "whole", text: "the whole answer" }
    )

    expect(acc.current_turn[:parts]).to eq([
      { kind: "generation", iteration: 1 },
      { kind: "thinking", iteration: 1, text: "a" },
      { kind: "text", iteration: 1, text: "Done" },
      { kind: "generation", iteration: 2 },
      { kind: "thinking", iteration: 2, text: "whole" },
      { kind: "text", iteration: 2, text: "the whole answer" }
    ])
  end

  it "keeps the streamed text on a transport retry (nothing had streamed yet)" do
    feed(
      { type: :turn_started, session_id: "s", prompt: "hi" },
      { type: :generation_started, iteration: 1 },
      { type: :generation_retrying, iteration: 1, attempt: 1 },
      { type: :generation_chunk, iteration: 1, thinking: "", text: "ok" }
    )

    expect(acc.current_turn[:parts]).to eq([{ kind: "generation", iteration: 1 }, { kind: "text", iteration: 1, text: "ok" }])
  end

  describe "#working_set" do
    let(:set_a) { { type: :working_set_updated, items: [{ kind: "file", key: "/a.rb" }], at: 3 } }
    let(:set_b) { { type: :working_set_updated, items: [{ kind: "file", key: "/b.rb" }], at: 5 } }

    it "keeps the running turn's last set, a copy, and drops it at the turn's end" do
      feed({ type: :turn_started, prompt: "hi" }, set_a, set_b)
      expect(acc.working_set).to eq(items: [{ kind: "file", key: "/b.rb" }], at: 5)
      acc.working_set[:items].clear
      expect(acc.working_set[:items].size).to eq(1)
      expect(acc.current_turn).not_to have_key(:working_set)

      feed({ type: :turn_completed })
      expect(acc.working_set).to be_nil
    end

    it "has none between turns, nor at a turn's start before the turn emits one" do
      feed(set_a)
      expect(acc.working_set).to be_nil

      feed({ type: :turn_started, prompt: "one" }, set_a, { type: :turn_canceled })
      feed({ type: :turn_started, prompt: "two" })
      expect(acc.working_set).to be_nil
    end
  end

  it "has nothing before a turn starts" do
    expect(acc.current_turn).to be_nil
    expect(acc.queued).to eq([])
  end

  it "keeps the turn's wall time from :turn_started (a joining page's gap divider), and no key when the event has none" do
    feed({ type: :turn_started, prompt: "hi", at: "2026-10-24T14:32:05.000+02:00" })
    expect(acc.current_turn[:at]).to eq("2026-10-24T14:32:05.000+02:00")

    feed({ type: :turn_started, prompt: "next" })
    expect(acc.current_turn).not_to have_key(:at)
  end

  it "keeps the turn's cut wait from :turn_started in the snapshot, and no key when the event has none" do
    feed({ type: :turn_started, prompt: "hi", cut_after: 0 })
    expect(acc.current_turn[:cut_after]).to eq(0)

    feed({ type: :turn_started, prompt: "next" })
    expect(acc.current_turn).not_to have_key(:cut_after)
  end

  it "keeps an agent's opening mark in the snapshot, its replay and the page's join, and no key for another's" do
    feed({ type: :turn_started, prompt: "hi", turn_id: "t1", agent: true, origin: { client_id: "agent:codex" } })

    expect(acc.current_turn[:agent]).to be(true)
    expect(described_class.replay_events(acc.current_turn).first).to include(agent: true)
    wire = described_class.from_wire(JSON.parse(JSON.generate(acc.current_turn)))
    expect(described_class.join_events(current_turn: wire).first).to include(agent: true)

    feed({ type: :turn_completed }, { type: :turn_started, prompt: "mine" })
    expect(acc.current_turn).not_to have_key(:agent)
    expect(described_class.replay_events(acc.current_turn).first).not_to have_key(:agent)
  end

  it "keeps the turn id in the live snapshot and its replayed opening event" do
    feed({ type: :turn_started, prompt: "hi", turn_id: "turn-1" })

    expect(acc.current_turn[:turn_id]).to eq("turn-1")
    expect(described_class.replay_events(acc.current_turn).first[:turn_id]).to eq("turn-1")
  end

  it "folds a running turn: prompt, origin, generations, thinking and text in order, tool calls" do
    feed(
      { type: :turn_started, session_id: "s", prompt: "hi", origin: { client_id: "web:1", enqueued_id: "e1" } },
      { type: :generation_started, iteration: 1 },
      { type: :generation_chunk, iteration: 1, content: "<think>a", thinking: "a", text: "" },
      { type: :generation_chunk, iteration: 1, content: "b", thinking: "b", text: "" },
      { type: :generation_chunk, iteration: 1, content: "</think>Hel", thinking: "", text: "Hel" },
      { type: :generation_chunk, iteration: 1, content: "lo", thinking: "", text: "lo" },
      { type: :tool_call_started, iteration: 1, call_index: 1, tool: "execute", params: "ls", call: { name: "execute" } },
      { type: :tool_call_completed, iteration: 1, call_index: 1, tool: "execute", output: "a.txt", output_truncated: false,
        activity: { status: "ok" } },
      { type: :generation_started, iteration: 2 },
      { type: :generation_chunk, iteration: 2, content: "Done" } # a profile that doesn't split thinking
    )

    turn = acc.current_turn
    expect(turn).to include(prompt: "hi", origin: { client_id: "web:1", enqueued_id: "e1" }, event_seq: 10)
    expect(turn[:parts]).to eq([
      { kind: "generation", iteration: 1 },
      { kind: "thinking", iteration: 1, text: "ab" },
      { kind: "text", iteration: 1, text: "Hello" },
      { kind: "tool", iteration: 1, call_index: 1, tool: "execute", params: "ls", status: "ok",
        output: "a.txt", output_truncated: false, duration_ms: 0 },
      { kind: "generation", iteration: 2 },
      { kind: "text", iteration: 2, text: "Done" }
    ])
    expect { JSON.generate(turn) }.not_to raise_error
  end

  it "keeps what an edit changed on its part, for a client that joins mid-turn" do
    diff = { text: "@@ -1 +1 @@\n-a\n+b", added: 1, removed: 1, truncated: false, new_file: false }
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "edit", params: "path=x" },
         { type: :tool_call_completed, iteration: 1, call_index: 1, tool: "edit", output: "Edited x", diff: diff,
           activity: { status: "ok" } })
    expect(acc.current_turn[:parts].last).to include(tool: "edit", diff: diff)
  end

  it "keeps a tool call's action and its duration, less an approval wait, so a join draws the live row" do
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "execute", params: "ls" })
    clock[0] += 2.5
    feed({ type: :tool_call_completed, iteration: 1, call_index: 1, tool: "execute", output: "x", waited_ms: 1000,
           activity: { action: "Running command", tool: "execute", params: "ls", status: "ok" } })
    expect(acc.current_turn[:parts].last).to include(action: "Running command", duration_ms: 1500)
  end

  it "takes a tool call's duration from the event when it carries one, and keeps and replays its tool_id" do
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "execute", params: "ls", tool_id: "t3" })
    clock[0] += 2.5
    feed({ type: :tool_call_completed, iteration: 1, call_index: 1, tool: "execute", output: "x", waited_ms: 1000,
           duration_ms: 1498, tool_id: "t3", activity: { tool: "execute", params: "ls", status: "ok" } })

    expect(acc.current_turn[:parts].last).to include(tool_id: "t3", duration_ms: 1498)
    replayed = described_class.replay_events(acc.current_turn).select { |e| e[:type].to_s.start_with?("tool_call") }
    expect(replayed.map { |e| e[:tool_id] }).to eq(%w[t3 t3])
    expect(replayed.last[:duration_ms]).to eq(1498)
  end

  it "keeps the event's web preview of a long output as the part's output, the reload's cut" do
    long = "x" * 5000
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "execute", params: "ls" },
         { type: :tool_call_completed, iteration: 1, call_index: 1, tool: "execute", output: long, preview: "head…tail",
           activity: { status: "ok" } })

    expect(acc.current_turn[:parts].last).to include(output: "head…tail", output_truncated: true)
  end

  it "gives a running call's part the time it has run so far, so a join times the row from its start" do
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "delegate", params: "task" })
    clock[0] += 42.25
    turn = acc.current_turn
    expect(turn[:parts].last).to include(status: "running", elapsed_ms: 42_250)
    expect(described_class.replay_events(turn).last).to include(type: :tool_call_started, tool: "delegate", elapsed_ms: 42_250)
  end

  it "keeps a plugin tool's label on its part" do
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "mcp_chrome_screenshot", label: "chrome: screenshot", params: "" })
    expect(acc.current_turn[:parts].last).to include(tool: "mcp_chrome_screenshot", label: "chrome: screenshot")
  end

  it "carries every ToolRowFields key live -> snapshot -> replay, each in its place" do
    fields = Samagotchi::ToolRowFields::KEYS.to_h { |key| [key, { "value" => key.to_s }] }
    activity_fields = fields.slice(*Samagotchi::ToolRowFields::ACTIVITY_KEYS)
    event_fields = fields.slice(*Samagotchi::ToolRowFields::EVENT_KEYS)
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "edit", params: "p", **fields },
         { type: :tool_call_completed, iteration: 1, call_index: 1, tool: "edit", output: "ok",
           activity: { tool: "edit", status: "ok", **activity_fields }, **event_fields })

    expect(acc.current_turn[:parts].last).to include(fields)
    started, completed = described_class.replay_events(acc.current_turn).last(2)
    expect(started).to include(type: :tool_call_started, **fields)
    expect(completed).to include(type: :tool_call_completed, **event_fields)
    expect(completed[:activity]).to include(activity_fields)
    expect(completed.keys & Samagotchi::ToolRowFields::ACTIVITY_KEYS).to be_empty
    expect(completed[:activity].keys & Samagotchi::ToolRowFields::EVENT_KEYS).to be_empty
  end

  it "keeps a tool call's title on its part" do
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "execute", params: 'command="cd /x && ls"', title: "ls" })
    expect(acc.current_turn[:parts].last).to include(tool: "execute", title: "ls")
  end

  it "keeps a grep's no-match on its part, and replays it in the activity" do
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "execute", params: "rg zzz" },
         { type: :tool_call_completed, iteration: 1, call_index: 1, tool: "execute", output: "exit: 1 (no output)",
           activity: { tool: "execute", status: "ok", no_match: true } })
    expect(acc.current_turn[:parts].last).to include(status: "ok", no_match: true)
    expect(described_class.replay_events(acc.current_turn).last[:activity]).to include(status: "ok", no_match: true)
  end

  it "keeps System 1's auto-allow on its part and replays it in the activity; other verdicts are not kept" do
    system_one = { rule: "git-push", verdict: "allow", decided_by: "system one", scope: "once", p: 0.97 }
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "execute", params: "git push" },
         { type: :tool_call_completed, iteration: 1, call_index: 1, tool: "execute", output: "",
           activity: { tool: "execute", status: "ok", guardrail: system_one } },
         { type: :tool_call_started, iteration: 1, call_index: 2, tool: "execute", params: "ls" },
         { type: :tool_call_completed, iteration: 1, call_index: 2, tool: "execute", output: "",
           activity: { tool: "execute", status: "ok", guardrail: system_one.merge(decided_by: "user") } })
    expect(acc.current_turn[:parts].map { |part| part[:guardrail] }).to eq([system_one, nil])
    completed = described_class.replay_events(acc.current_turn).select { |event| event[:type] == :tool_call_completed }
    expect(completed.first[:activity]).to include(guardrail: system_one)
    expect(completed.last[:activity]).not_to have_key(:guardrail)
  end

  it "keeps the name the model called an aliased tool by on its part, and replays it" do
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "execute", params: "ls", called_as: "bash" },
         { type: :tool_call_completed, iteration: 1, call_index: 1, tool: "execute", output: "",
           activity: { tool: "execute", status: "ok", called_as: "bash" } })
    expect(acc.current_turn[:parts].last).to include(tool: "execute", called_as: "bash")
    started, completed = described_class.replay_events(acc.current_turn).last(2)
    expect(started).to include(type: :tool_call_started, called_as: "bash")
    expect(completed[:activity]).to include(called_as: "bash")
  end

  it "keeps a tool call's view (its full command) on its part" do
    view = { command: "cd /x && ls\n  -la", cwd: "lib" }
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "execute", params: 'command="cd /x && ls -la"', view: view },
         { type: :tool_call_started, iteration: 1, call_index: 2, tool: "read", params: 'path="a"' })
    expect(acc.current_turn[:parts].map { |part| part[:view] }).to eq([view, nil])
  end

  it "keeps each of the turn's rows as a notice part holding its event, in stream order" do
    question = { id: "q1", question: "Which?", options: %w[A B], status: "pending" }
    feed({ type: :turn_started, prompt: "hi" },
         { type: :generation_chunk, iteration: 1, content: "Hm" },
         { type: :hook_notice, hook: "known_names.rb (bundle known-names)", text: "rejected execute", level: :info },
         { type: :hook_notice, hook: "s.rb", text: "sources: a", level: :info, fallback_for: :display },
         { type: :empty_answer_retry, iteration: 1, attempt: 1, of: 1, finish_reason: "stop", thinking_chars: 40 },
         { type: :empty_answer_retry, iteration: 2, attempt: 1, of: 1, stopped_by: "loop-guard" },
         { type: :steer_cut, iteration: 2, source: "chi_send" },
         { type: :llm_context_edited, moment: "request", why: "payoff", freed_tokens: 1, tail_tokens: 2, staged: 0,
           text: "✂ x", groups: [{ kind: "stale", items: [] }] },
         { type: :question_requested, pending_question: question },
         { type: :question_answered, id: "q1", answer: { selected: ["A"] } },
         { type: :question_cancelled, id: "q2", reason: "turn ended" })

    expect(acc.current_turn[:parts]).to eq([
      { kind: "text", iteration: 1, text: "Hm" },
      { kind: "notice", event: { type: "hook_notice", hook: "known_names.rb (bundle known-names)", text: "rejected execute", level: :info } },
      { kind: "notice", event: { type: "hook_notice", hook: "s.rb", text: "sources: a", level: :info, fallback_for: :display } },
      { kind: "notice", event: { type: "empty_answer_retry", iteration: 1, attempt: 1, of: 1 } },
      { kind: "notice", event: { type: "empty_answer_retry", iteration: 2, attempt: 1, of: 1, stopped_by: "loop-guard" } },
      { kind: "notice", event: { type: "steer_cut", iteration: 2, source: "chi_send" } },
      { kind: "notice", event: { type: "llm_context_edited", moment: "request", why: "payoff", freed_tokens: 1, tail_tokens: 2,
                                 staged: 0, text: "✂ x", groups: [{ kind: "stale", items: [] }] } },
      { kind: "notice", event: { type: "question_requested", pending_question: question } },
      { kind: "notice", event: { type: "question_answered", id: "q1", answer: { selected: ["A"] } } },
      { kind: "notice", event: { type: "question_cancelled", id: "q2", reason: "turn ended" } }
    ])
    expect(JSON.parse(JSON.generate(acc.current_turn))["parts"][1]["event"]).to include("type" => "hook_notice", "level" => "info")
  end

  it "replays a notice part whose event type isn't a name (a damaged drawing) as nothing" do
    parts = [{ kind: "notice", event: { type: 7 } }, { kind: "notice", event: { type: "steer_cut", iteration: 1 } }]
    events = described_class.replay_events({ prompt: "hi", parts: parts })
    expect(events.map { |event| event[:type] }).to eq(%i[turn_started steer_cut])
  end

  it "keeps no notice part outside a turn, and no provider retry (a status, not a row)" do
    feed({ type: :hook_notice, hook: "h", text: "between", level: :info, between_turns: true },
         { type: :turn_started, prompt: "hi" },
         { type: :generation_retrying, iteration: 1, attempt: 1, max_retries: 3, status: 503 })

    expect(acc.current_turn[:parts]).to eq([])
  end

  it "caps a tool's output at the web preview cap, as a reload does" do
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "read" },
         { type: :tool_call_completed, iteration: 1, call_index: 1, tool: "read", output: "x" * 20_000, activity: {} })

    tool = acc.current_turn[:parts].last
    expect(tool[:output].size).to eq(Samagotchi::ToolOutputCut::WEB_PREVIEW_CHARS)
    expect(tool).to include(status: "ok", output_truncated: true)
  end

  it "keeps the head and the tail of any other tool's output past the cap" do
    output = "#{"x\n" * 10_000}exit: 1"
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "execute" },
         { type: :tool_call_completed, iteration: 1, call_index: 1, tool: "execute", output: output, activity: {} })

    tool = acc.current_turn[:parts].last
    expect(tool[:output]).to start_with("x\n").and end_with("x\nexit: 1")
    expect(tool[:output]).to include("\n[cut: ")
    expect(tool[:output].size).to be <= Samagotchi::ToolOutputCut::WEB_PREVIEW_CHARS
  end

  it "flags an execute output past the web preview cap as cut, and keeps a shorter one whole" do
    long = "#{"y" * 3000}
exit: 0"
    short = "#{"z" * 1500}
exit: 0"
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "execute" },
         { type: :tool_call_completed, iteration: 1, call_index: 1, tool: "execute", output: long, activity: {} },
         { type: :tool_call_started, iteration: 1, call_index: 2, tool: "execute" },
         { type: :tool_call_completed, iteration: 1, call_index: 2, tool: "execute", output: short, activity: {} })

    cut, whole = acc.current_turn[:parts].last(2)
    expect(cut[:output].size).to be <= Samagotchi::ToolOutputCut::WEB_PREVIEW_CHARS
    expect(cut).to include(output_truncated: true)
    expect(whole).to include(output: short, output_truncated: false)
  end

  it "keeps a long hand-over's task id in its part, for the Bridge's own tasks" do
    output = "[execute]\nStill running at the 120s limit: moved to a background task, not killed.\n" \
             "task_id: t-hand\nWait for it with task_wait.\nstdout (so far, tail):\n#{"o\n" * 3000}"
    feed({ type: :turn_started, prompt: "hi" },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "execute" },
         { type: :tool_call_completed, iteration: 1, call_index: 1, tool: "execute", output: output, activity: {} })

    tool = acc.current_turn[:parts].last
    expect(tool[:output_truncated]).to be(true)
    expect(Samagotchi::TaskTranscript.created_id("execute", tool[:output])).to eq("t-hand")
  end

  it "tracks the pending question until it is answered or cancelled" do
    question = { id: "q1", question: "Which?", options: %w[A B], status: "pending" }
    feed({ type: :turn_started, prompt: "hi" }, { type: :question_requested, pending_question: question })
    expect(acc.current_turn[:pending_question]).to eq(question)

    feed({ type: :question_answered, id: "q1", answer: { selected: ["A"] } })
    expect(acc.current_turn[:pending_question]).to be_nil

    feed({ type: :question_requested, pending_question: question }, { type: :question_cancelled, id: "q1" })
    expect(acc.current_turn[:pending_question]).to be_nil
  end

  it "keeps a relay marker on the pending question, and drops it when cleared" do
    question = { id: "q1", question: "Run?", options: %w[A B], status: "pending" }
    feed({ type: :turn_started, prompt: "hi" }, { type: :question_requested, pending_question: question },
         { type: :question_relay, id: "other", relayed_to: { relay_id: "r0" } })
    expect(acc.current_turn[:pending_question]).to eq(question)

    feed({ type: :question_relay, id: "q1", relayed_to: { relay_id: "r1" } })
    expect(acc.current_turn[:pending_question]).to eq(question.merge(relayed_to: { relay_id: "r1" }))
    feed({ type: :question_relay, id: "q1", relayed_to: nil, reason: "parent_gone" })
    expect(acc.current_turn[:pending_question]).to eq(question)
  end

  it "records steering input with its senders" do
    feed({ type: :turn_started, prompt: "hi" },
         { type: :input_merged, count: 1, origins: [{ client_id: "tui:1", enqueued_id: "e2" }] },
         { type: :pending_input_merged, iteration: 2, count: 1, content: "also this" })

    expect(acc.current_turn[:parts]).to eq([
      { kind: "input", iteration: 2, text: "also this", origins: [{ client_id: "tui:1", enqueued_id: "e2" }] }
    ])
  end

  it "records a plugin's steers after the user's input, the input keeping its senders" do
    origins = [{ client_id: "tui:1", enqueued_id: "e2" }]
    feed({ type: :turn_started, prompt: "hi" },
         { type: :input_merged, count: 1, origins: origins },
         { type: :pending_input_merged, iteration: 2, count: 1, content: "also this",
           steers: [{ source: "check-in", text: "how's it going?" }] })

    expect(acc.current_turn[:parts]).to eq([
      { kind: "input", iteration: 2, text: "also this", origins: origins },
      { kind: "steer", iteration: 2, source: "check-in", text: "how's it going?" }
    ])
    expect(described_class.messages_of(acc.current_turn).last(2)).to eq([
      { role: "user", content: "also this" },
      { role: "user", kind: "steer", source: "check-in", content: "how's it going?" }
    ])
  end

  it "names a participant's prompt and merged input as theirs, live and replayed; the owner's carry no author" do
    feed({ type: :turn_started, prompt: "is step 3 safe?", author: "p:p_1", author_name: "Alex",
           origin: { client_id: "participant:p_1", author: "p:p_1" } },
         { type: :pending_input_merged, iteration: 2, count: 1, content: "and step 4?", author: "p:p_1", author_name: "Alex" })

    expect(described_class.messages_of(acc.current_turn)).to eq([
      { role: "user", content: "is step 3 safe?", author: "p:p_1", author_name: "Alex" },
      { role: "user", content: "and step 4?", author: "p:p_1", author_name: "Alex" }
    ])
    expect(described_class.replay_events(acc.current_turn).first).to include(author: "p:p_1", author_name: "Alex")

    feed({ type: :turn_completed }, { type: :turn_started, prompt: "mine" })
    expect(described_class.messages_of(acc.current_turn)).to eq([{ role: "user", content: "mine" }])
    expect(described_class.replay_events(acc.current_turn).first.keys).not_to include(:author, :author_name)
  end

  it "a steer-only merge adds no input part and leaves the senders for the user's own merge" do
    origins = [{ client_id: "web:1", enqueued_id: "e3" }]
    feed({ type: :turn_started, prompt: "hi" },
         { type: :input_merged, count: 1, origins: origins },
         { type: :pending_input_merged, iteration: 2, count: 0, content: nil, steers: [{ source: "check-in", text: "nudge" }] },
         { type: :pending_input_merged, iteration: 3, count: 1, content: "late line" })

    expect(acc.current_turn[:parts]).to eq([
      { kind: "steer", iteration: 2, source: "check-in", text: "nudge" },
      { kind: "input", iteration: 3, text: "late line", origins: origins }
    ])
  end

  it "keeps queued turns until they start or merge" do
    feed({ type: :turn_enqueued, enqueued_id: "e1", client_id: "web:1", prompt: "one" },
         { type: :turn_enqueued, enqueued_id: "e2", client_id: "tui:1", prompt: "two" },
         { type: :turn_enqueued, enqueued_id: "e3", client_id: "tui:1", prompt: "three" })
    expect(acc.queued.map { |q| q[:enqueued_id] }).to eq(%w[e1 e2 e3])

    feed({ type: :turn_started, prompt: "one", origin: { client_id: "web:1", enqueued_id: "e1" } },
         { type: :input_merged, count: 1, origins: [{ client_id: "tui:1", enqueued_id: "e2" }] })
    expect(acc.queued).to eq([{ enqueued_id: "e3", client_id: "tui:1", prompt: "three" }])
  end

  it "drops a queued turn taken back before it ran (:turn_dequeued), during a turn and between turns" do
    feed({ type: :turn_started, prompt: "long" },
         { type: :turn_enqueued, enqueued_id: "e1", client_id: "web:1", prompt: "one", delivery: "queue" },
         { type: :turn_enqueued, enqueued_id: "e2", client_id: "web:1", prompt: "two", delivery: "queue" },
         { type: :turn_dequeued, enqueued_id: "e2", client_id: "tui:1" })
    expect(acc.queued.map { |q| q[:enqueued_id] }).to eq(%w[e1])

    feed({ type: :turn_completed, session_id: "s" }, { type: :turn_dequeued, enqueued_id: "e1", client_id: "web:1" })
    expect(acc.queued).to eq([])
  end

  it "keeps a queued turn's delivery (a reload draws it as queued for after the turn)" do
    feed({ type: :turn_started, prompt: "long" },
         { type: :turn_enqueued, enqueued_id: "e1", client_id: "web:1", prompt: "later", delivery: "queue" },
         { type: :turn_enqueued, enqueued_id: "e2", client_id: "web:1", prompt: "now" })
    expect(acc.queued).to eq([{ enqueued_id: "e1", client_id: "web:1", prompt: "later", delivery: "queue" },
                              { enqueued_id: "e2", client_id: "web:1", prompt: "now" }])
  end

  it "keeps commands queued for after the turn until they run or are dropped, not a plain or anytime one" do
    feed({ type: :turn_started, prompt: "hi" },
         { type: :command_queued, command_id: "c1", client_id: "web:1", line: "/model x", waits: "turn_end" },
         { type: :command_queued, command_id: "c2", client_id: "tui:1", line: "!ls", waits: "turn_end" },
         { type: :command_queued, command_id: "c3", client_id: "tui:1", line: "/help", anytime: true },
         { type: :command_queued, command_id: "c4", client_id: "tui:1", line: "!rollback" })
    expect(acc.queued_commands).to eq([{ command_id: "c1", client_id: "web:1", line: "/model x", waits: "turn_end" },
                                       { command_id: "c2", client_id: "tui:1", line: "!ls", waits: "turn_end" }])

    feed({ type: :command_ran, command_id: "c4", status: "busy" }, { type: :turn_canceled },
         { type: :command_ran, command_id: "c2", status: "dropped", queued: true })
    expect(acc.queued_commands.map { |c| c[:command_id] }).to eq(%w[c1])
    feed({ type: :command_ran, command_id: "c1", status: "ok", queued: true })
    expect(acc.queued_commands).to eq([])
  end

  it "has the shell command that runs from its :command_started to its :command_ran, out of the queued ones" do
    expect(acc.running_command).to be_nil
    feed({ type: :command_queued, command_id: "c1", client_id: "web:1", line: "! sleep 5", waits: "turn_end" },
         { type: :command_started, command_id: "c1", client_id: "web:1", line: "! sleep 5", at: "T1", queued: true },
         { type: :command_queued, command_id: "c2", client_id: "tui:1", line: "! b", waits: "command_end" })
    expect(acc.running_command).to eq({ command_id: "c1", client_id: "web:1", line: "! sleep 5", at: "T1" })
    expect(acc.queued_commands).to eq([{ command_id: "c2", client_id: "tui:1", line: "! b", waits: "command_end" }])

    feed({ type: :command_ran, command_id: "c9", status: "ok" })
    expect(acc.running_command).to include(command_id: "c1")
    feed({ type: :command_ran, command_id: "c1", status: "ok" })
    expect(acc.running_command).to be_nil
  end

  it "keeps a waiting command once when what it waits for changes, and drops it when it ran, marked queued or not" do
    feed({ type: :command_queued, command_id: "c1", client_id: "web:1", line: "/model x", waits: "command_end" },
         { type: :command_queued, command_id: "c2", client_id: "web:1", line: "/model y", waits: "command_end" },
         { type: :command_queued, command_id: "c1", client_id: "web:1", line: "/model x", waits: "turn_end" })
    expect(acc.queued_commands.map { |c| c.values_at(:command_id, :waits) }).to eq([%w[c1 turn_end], %w[c2 command_end]])
    feed({ type: :command_ran, command_id: "c2", status: "ok" })
    expect(acc.queued_commands.map { |c| c[:command_id] }).to eq(%w[c1])
  end

  it "leaves a card's action out of the queued commands: the card is its echo, live and after a reload" do
    feed({ type: :turn_started, prompt: "hi" },
         { type: :command_queued, command_id: "c1", client_id: "web:1", line: "/pr-attach 42", waits: "turn_end", card: true })
    expect(acc.queued_commands).to eq([])
  end

  it "clears the turn when it completes, is canceled or fails" do
    %i[turn_completed turn_canceled turn_failed].each do |ending|
      feed({ type: :turn_started, prompt: "hi" }, { type: :generation_chunk, iteration: 1, content: "x" })
      expect(acc.current_turn).not_to be_nil
      feed({ type: ending })
      expect(acc.current_turn).to be_nil
    end
  end

  describe "the turn-end hook (on_turn_end)" do
    let(:ends) { [] }
    let(:hooked) { described_class.new(clock: -> { clock[0] }, on_turn_end: ->(turn, event) { ends << [turn, event] }) }

    it "gets the turn's final fold and its end event, before the turn is cleared" do
      hooked.call({ type: :turn_started, prompt: "hi", turn_id: "t1" })
      hooked.call({ type: :generation_chunk, iteration: 1, text: "done", thinking: "" })
      hooked.call({ type: :turn_completed, turn_id: "t1", kept_from: 1, kept_to: 3 })

      expect(ends.size).to eq(1)
      turn, event = ends.first
      expect(turn).to include(prompt: "hi", turn_id: "t1", parts: [{ kind: "text", iteration: 1, text: "done" }])
      expect(event).to include(type: :turn_completed, kept_from: 1, kept_to: 3)
      expect(hooked.current_turn).to be_nil
    end

    it "keeps folding and clears the turn when the hook raises" do
      raising = described_class.new(on_turn_end: ->(*) { raise "disk full" })
      allow(Samagotchi::Log).to receive(:warn)
      raising.call({ type: :turn_started, prompt: "hi" })
      raising.call({ type: :turn_failed })

      expect(raising.current_turn).to be_nil
      expect(Samagotchi::Log).to have_received(:warn).with(:bridge, "turn_end_hook_failed", error: "RuntimeError: disk full")
      raising.call({ type: :turn_started, prompt: "again" })
      expect(raising.current_turn).to include(prompt: "again")
    end

    it "is not called without a turn" do
      hooked.call({ type: :turn_completed })
      expect(ends).to eq([])
    end
  end

  describe "a card the turn shows (in_turn)" do
    let(:card) { { type: :card, id: "check-in", source: "check-in", title: "Check in", body: "how is it going?", level: "info", actions: [] } }

    it "is a part of the turn in its place, replaced in place by a card with its id" do
      feed({ type: :turn_started, prompt: "hi" }, { type: :generation_started, iteration: 1 },
           card.merge(in_turn: true),
           { type: :tool_call_started, iteration: 1, call_index: 1, tool: "read", params: "a" },
           card.merge(in_turn: true, body: "still there?"))

      parts = acc.current_turn[:parts]
      expect(parts.map { |part| part[:kind] }).to eq(%w[generation card tool])
      expect(parts[1]).to eq(kind: "card", id: "check-in", event: card.except(:type).merge(body: "still there?"))
    end

    it "leaves out a card shown beside the turn (not in_turn), and any card between turns" do
      feed({ type: :turn_started, prompt: "hi" }, card.merge(in_turn: false))
      expect(acc.current_turn[:parts]).to eq([])
    end

    it "is skipped by the replay unless asked for (a running turn's join takes cards from CardStore), and never a message" do
      feed({ type: :turn_started, prompt: "hi", turn_id: "t1" }, { type: :generation_started, iteration: 1 }, card.merge(in_turn: true))
      turn = acc.current_turn

      expect(described_class.replay_events(turn).map { |e| e[:type] }).to eq(%i[turn_started generation_started])
      expect(described_class.replay_events(turn, cards: true).last).to eq(card.merge(in_turn: true))
      expect(described_class.join_events(current_turn: turn).map { |e| e[:type] }).not_to include(:card)
      expect(described_class.messages_of(turn)).to eq([{ role: "user", content: "hi", turn_id: "t1" }])
    end

    describe "a settle part (where it stopped waiting)" do
      let(:asking) { card.merge(in_turn: true, title: "3 tool calls", actions: [{ label: "Nudge", command: "/checkin nudge" }]) }
      let(:read) { { type: :tool_call_started, iteration: 1, call_index: 1, tool: "read", params: "a" } }

      def kinds = acc.current_turn[:parts].map { |part| part[:kind] }
      def settles = acc.current_turn[:parts].select { |part| part[:kind] == "settle" }

      it "marks the place an update ends its asking, after the card replaced in place" do
        feed({ type: :turn_started, prompt: "hi" }, { type: :generation_started, iteration: 1 }, asking, read,
             card.merge(in_turn: true, title: "check-in"))

        expect(kinds).to eq(%w[generation card tool settle])
        expect(settles).to eq([{ kind: "settle", of: "card", id: "check-in", was: "asks", now: nil }])
        expect(acc.current_turn[:parts][1][:event][:title]).to eq("check-in")
      end

      it "writes one per change of wait kind: none for a title-only update, one asks → warn, one warn → none" do
        feed({ type: :turn_started, prompt: "hi" }, asking, asking.merge(title: "4 tool calls"), asking.merge(title: "5 tool calls"),
             card.merge(in_turn: true, level: "warn"), card.merge(in_turn: true, level: "warn", title: "still"),
             card.merge(in_turn: true, level: "info"))

        expect(settles.map { |part| part.slice(:was, :now) }).to eq([{ was: "asks", now: "warn" }, { was: "warn", now: nil }])
      end

      it "writes none for a card that never waited, nor for one that starts waiting later" do
        feed({ type: :turn_started, prompt: "hi" }, card.merge(in_turn: true), card.merge(in_turn: true, body: "x"), asking)

        expect(settles).to eq([])
      end

      it "replays as a part_settled at its place, with or without cards, and never a message" do
        feed({ type: :turn_started, prompt: "hi", turn_id: "t1" }, { type: :generation_started, iteration: 1 }, asking, read,
             card.merge(in_turn: true))
        turn = acc.current_turn
        settled = { type: :part_settled, of: "card", id: "check-in", was: "asks", now: nil }

        expect(described_class.replay_events(turn, cards: true).map { |e| e[:type] }).to eq(%i[turn_started generation_started card tool_call_started part_settled])
        expect(described_class.replay_events(turn, cards: true).last).to eq(settled)
        expect(described_class.replay_events(turn).last).to eq(settled)
        expect(described_class.messages_of(turn)).to eq([{ role: "user", content: "hi", turn_id: "t1" }])
      end
    end
  end

  it "keeps the last idle recap until the next turn starts" do
    expect(acc.recap).to be_nil
    feed({ type: :recap_ready, recap: "We talked about cats.", generation: 1 })
    expect(acc.recap).to eq("We talked about cats.")
    expect(acc.current_turn).to be_nil

    feed({ type: :turn_started, session_id: "s", prompt: "more" })
    expect(acc.recap).to be_nil
  end

  it "ignores a recap that lands after a turn started (it describes the chat before it)" do
    feed({ type: :turn_started, session_id: "s", prompt: "more" })
    feed({ type: :recap_ready, recap: "stale", generation: 1, covered: 4 })
    expect(acc.recap).to be_nil
  end

  it "keeps the pending continue offer until it is resolved, across turns in between" do
    context = { original_prompt: "the task", tool_trace: ["execute status=ok"], last_model_intent: "" }
    expect(acc.continue_offer).to be_nil

    feed({ type: :continue_offered, context: context, no_interrupt: false })
    expect(acc.continue_offer).to eq(context: context, no_interrupt: false)

    feed({ type: :continue_resolved, decision: "resume", client_id: "web:1" }, { type: :turn_started, continue: true })
    expect(acc.continue_offer).to be_nil

    feed({ type: :continue_offered, context: context, no_interrupt: true })
    offer = acc.continue_offer
    offer[:context][:original_prompt] << " changed"
    expect(acc.continue_offer[:context][:original_prompt]).to eq("the task")
  end

  it "hands out copies that later events don't change" do
    feed({ type: :turn_started, prompt: "hi" }, { type: :generation_chunk, iteration: 1, content: "a" })
    snapshot = acc.current_turn
    feed({ type: :generation_chunk, iteration: 1, content: "b" })

    expect(snapshot[:parts].first[:text]).to eq("a")
    expect(acc.current_turn[:parts].first[:text]).to eq("ab")
  end

  describe ".replay_events" do
    # Shared with the web's join (.join_events below).
    let(:fixture) { JSON.parse(File.read(File.expand_path("../shared/turn_snapshot.json", __dir__))) }
    let(:symbolize) { ->(value) { described_class.from_wire(value).then { |e| e.merge(type: e[:type].to_sym) } } }

    it "replays the turn in progress as the live events the page's join has (the queue and the page's own keys left out)" do
      turn = described_class.from_wire(fixture.dig("snapshot", "current_turn"))
      expected = fixture["events"].reject { |e| %w[turn_enqueued command_queued].include?(e["type"]) }.map(&symbolize)
      expected[0] = expected.first.except(:at, :cut_after)
      expect(described_class.replay_events(turn, started_at: fixture.dig("snapshot", "started_at"))).to eq(expected)
    end

    it "replays what it folded" do
      feed({ type: :turn_started, prompt: "hi", origin: { client_id: "web:1" } },
           { type: :generation_chunk, iteration: 1, content: "a", thinking: "", text: "a" },
           { type: :tool_call_started, iteration: 1, call_index: 1, tool: "read", params: "p" },
           { type: :tool_call_completed, iteration: 1, call_index: 1, tool: "read", output: "x",
             activity: { action: "Reading file", tool: "read", params: "p", status: "ok" } })
      expect(described_class.replay_events(acc.current_turn).map { |e| e[:type] })
        .to eq(%i[turn_started generation_chunk generation_completed tool_call_started tool_call_completed])
    end

    it "replays a generation that has sent nothing yet, so a join during a hold shows its live step" do
      feed({ type: :turn_started, prompt: "hi", origin: { client_id: "web:1" } },
           { type: :generation_started, iteration: 1, context_window_tokens: 8192 },
           { type: :generation_chunk, iteration: 1, content: "a", thinking: "", text: "a" },
           { type: :generation_completed, iteration: 1 },
           { type: :tool_call_started, iteration: 1, call_index: 0, tool: "read", params: "p" },
           { type: :tool_call_completed, iteration: 1, call_index: 0, tool: "read", output: "x", activity: { status: "ok" } },
           { type: :generation_started, iteration: 2, context_window_tokens: 8192 })
      expect(described_class.replay_events(acc.current_turn).map { |e| e[:type] })
        .to eq(%i[turn_started generation_started generation_chunk generation_completed tool_call_started tool_call_completed
                  generation_started])
      expect(described_class.replay_events(acc.current_turn).last).to eq(type: :generation_started, iteration: 2)
    end

    it "replays a step-limit Continue's turn_started as resumed, a plain continue's without the key" do
      feed({ type: :turn_started, prompt: nil, continue: true, resumed: true })
      expect(described_class.replay_events(acc.current_turn).first).to include(continue: true, resumed: true)

      feed({ type: :turn_started, prompt: nil, continue: true })
      expect(described_class.replay_events(acc.current_turn).first).not_to have_key(:resumed)
    end

    it "has nothing to replay with no turn" do
      expect(described_class.replay_events(nil)).to eq([])
    end
  end

  describe ".join_events" do
    # The page's unfold (chi web's `replay`).
    let(:fixture) { JSON.parse(File.read(File.expand_path("../shared/turn_snapshot.json", __dir__))) }

    def join(snapshot)
      wire = described_class.from_wire(snapshot)
      described_class.join_events(current_turn: wire[:current_turn], queued: wire[:queued], queued_commands: wire[:queued_commands],
                                  running_command: wire[:running_command], started_at: wire[:started_at])
    end

    # Through JSON, as chi web sends them: the page reads strings.
    def wire(events) = JSON.parse(JSON.generate(events))

    it "is the turn's live events, then the queued prompts and commands, as the page replays them" do
      expect(wire(join(fixture["snapshot"]))).to eq(fixture["events"])
    end

    it "is, with no turn, the shell command that runs, then what waits behind it with its own waits" do
      expect(wire(join(fixture.dig("command", "snapshot")))).to eq(fixture.dig("command", "events"))
    end

    it "names a pair participant's turn with every author key, its mode too" do
      expect(wire(join(fixture.dig("pair", "snapshot")))).to eq(fixture.dig("pair", "events"))
    end

    it "is the queue alone with no turn, and nothing with neither" do
      events = described_class.join_events(current_turn: nil, queued: [{ enqueued_id: "e1", client_id: "web:a", prompt: "p" }])
      expect(events).to eq([{ type: :turn_enqueued, enqueued_id: "e1", client_id: "web:a", prompt: "p" }])
      expect(described_class.join_events(current_turn: nil)).to eq([])
    end
  end

  describe ".from_wire" do
    it "symbolizes a snapshot's keys all the way down and leaves the values" do
      expect(described_class.from_wire({ "a" => [{ "b" => "c" }], "d" => { "e" => 1 } })).to eq(a: [{ b: "c" }], d: { e: 1 })
    end
  end
end
