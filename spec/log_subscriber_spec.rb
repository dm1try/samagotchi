# frozen_string_literal: true

require "samagotchi/log_subscriber"
require "samagotchi/engine"
require "samagotchi/session"
require "fileutils"
require "tmpdir"
require "support/test_backend"

RSpec.describe Samagotchi::LogSubscriber do
  # BackgroundThread's process-wide records can land here; they are not this subscriber's session trail.
  BACKGROUND_THREAD_EVENTS = %w[loop_ended loop_died].freeze

  let(:dir) { Dir.mktmpdir("samagotchi-log") }
  let(:path) { File.join(dir, "chi.log") }
  let(:now) { [100.0] }
  let(:subscriber) { described_class.new(session_id: -> { "0123456789abcdef" }, clock: -> { now.first }) }

  before { Samagotchi::Log.configure(path: path) }
  after { FileUtils.remove_entry(dir) if File.directory?(dir) }

  def records
    return [] unless File.exist?(path)

    File.open(path) do |io|
      Samagotchi::LogLine.each_record(io).reject { |record| BACKGROUND_THREAD_EVENTS.include?(record.event) }.to_a
    end
  end

  def feed(*events)
    events.each { |event| subscriber.call(event) }
  end

  it "logs a merge's steers by count and source, never their text" do
    feed({ type: :pending_input_merged, iteration: 3, count: 1, content: "user text",
           steers: [{ source: "check-in", text: "secret nudge" }] },
         { type: :pending_input_merged, iteration: 4, count: 1, content: "more" })

    expect(records.map { |r| r.fields }).to eq([
      { "iteration" => "3", "count" => "1", "steers" => "1", "steer_sources" => "check-in" },
      { "iteration" => "4", "count" => "1" }
    ])
    expect(File.read(path)).not_to include("secret nudge", "user text")
  end

  it "names the queued messages a merge took into the turn, by their enqueued_id" do
    feed({ type: :input_merged, count: 3, origins: [{ client_id: "tui:1", enqueued_id: "e2" }, { client_id: "child:abc" }, { enqueued_id: "e3" }] },
         { type: :input_merged, count: 1, origins: [] })

    expect(records.map { |r| [r.event, r.fields] }).to eq([
      ["input_merged", { "count" => "3", "enqueued_ids" => "e2,e3" }], ["input_merged", { "count" => "1" }]
    ])
  end

  it "writes a turn with its generations and tools, timed by pairing starts and ends" do
    feed({ type: :turn_started, session_id: "0123456789abcdef", prompt: "secret prompt", origin: { client_id: "web:tab1" } },
         { type: :generation_started, iteration: 1, profile: "qwen36" })
    now[0] = 101.5
    feed({ type: :generation_chunk, iteration: 1, text: "x" },
         { type: :generation_completed, iteration: 1, served_model: "Qwen3.6", requested_model: "qwen", content_length: 42,
           thinking_chars: 900 },
         { type: :tool_call_started, iteration: 1, call_index: 0, tool: "read" })
    now[0] = 101.75
    feed({ type: :tool_call_completed, iteration: 1, call_index: 0, tool: "read", output: "[read]\nfile body", output_truncated: false })
    now[0] = 103.0
    feed({ type: :turn_completed, turn_summary: { output: "the answer", tool_activity: [{}] } })

    expect(records.map { |r| [r.level, r.tag, r.sid, r.event, r.fields] }).to eq([
      ["INFO", "turn", "01234567", "turn_started", { "session" => "0123456789abcdef", "prompt_chars" => "13", "client_id" => "web:tab1" }],
      ["INFO", "turn", "01234567", "generation_completed",
       { "iteration" => "1", "ms" => "1500", "served_model" => "Qwen3.6", "requested_model" => "qwen", "content_length" => "42",
         "thinking_chars" => "900" }],
      ["INFO", "turn", "01234567", "tool_call_completed", { "iteration" => "1", "tool" => "read", "ms" => "250", "output_chars" => "16" }],
      ["INFO", "turn", "01234567", "turn_completed", { "ms" => "3000", "result_chars" => "10", "tools" => "1" }]
    ])
    expect(File.read(path)).not_to include("secret prompt", "the answer", "file body")
  end

  it "names the provider that served a generation, and drops the key when it says none" do
    feed({ type: :generation_started, iteration: 1 },
         { type: :generation_completed, iteration: 1, served_model: "Qwen3.6", requested_model: "qwen",
           served_provider: "Fireworks", content_length: 42, thinking_chars: 900 },
         { type: :generation_started, iteration: 2 },
         { type: :generation_completed, iteration: 2, served_model: "Qwen3.6", requested_model: "qwen",
           content_length: 42, thinking_chars: 900 })

    expect(records.map { |r| r.fields.slice("served_model", "provider") }).to eq([
      { "served_model" => "Qwen3.6", "provider" => "Fireworks" },
      { "served_model" => "Qwen3.6" }
    ])
  end

  it "writes a generation's prompt-cache counts: prompt, cached and, when the server wrote any, cache writes" do
    feed({ type: :generation_started, iteration: 1 },
         { type: :generation_completed, iteration: 1, content_length: 4, prompt_tokens: 11_892, cached_tokens: 11_370,
           cache_write_tokens: nil },
         { type: :generation_started, iteration: 2 },
         { type: :generation_completed, iteration: 2, content_length: 4, prompt_tokens: 14_800, cached_tokens: 0,
           cache_write_tokens: 14_728 },
         { type: :generation_started, iteration: 3 },
         { type: :generation_completed, iteration: 3, content_length: 4, prompt_tokens: 15_000, cached_tokens: 9_000,
           reprefill_tokens: 5_800 })

    expect(records.map { |r| r.fields.slice("prompt", "cached", "cache_write", "reprefill") }).to eq([
      { "prompt" => "11892", "cached" => "11370" },
      { "prompt" => "14800", "cached" => "0", "cache_write" => "14728" },
      { "prompt" => "15000", "cached" => "9000", "reprefill" => "5800" }
    ])
  end

  it "logs out without draft counts and keeps sent zero draft counts" do
    feed({ type: :generation_started, iteration: 1 },
         { type: :generation_completed, iteration: 1, out: 0 },
         { type: :generation_started, iteration: 2 },
         { type: :generation_completed, iteration: 2, out: 4, draft_n: 0, draft_accepted: 0 })

    expect(records.map { |r| r.fields.slice("out", "draft_n", "draft_accepted") }).to eq([
      { "out" => "0" },
      { "out" => "4", "draft_n" => "0", "draft_accepted" => "0" }
    ])
  end

  it "writes an empty-answer retry and a generation's finish reason" do
    feed({ type: :generation_started, iteration: 1 },
         { type: :generation_completed, iteration: 1, content_length: 0, thinking_chars: 240_000, finish_reason: "length" },
         { type: :empty_answer_retry, iteration: 1, attempt: 1, of: 1, finish_reason: "length", thinking_chars: 240_000 })

    expect(records.map { |r| [r.event, r.fields.slice("finish_reason", "attempt", "of", "thinking_chars")] }).to eq([
      ["generation_completed", { "finish_reason" => "length", "thinking_chars" => "240000" }],
      ["empty_answer_retry", { "finish_reason" => "length", "attempt" => "1", "of" => "1", "thinking_chars" => "240000" }]
    ])
  end

  it "reads only subscriber records when a background loop ends with the process session id" do
    Samagotchi::Log.session_id = "0123456789abcdef"
    feed({ type: :generation_completed, iteration: 1, content_length: 1 })

    thread = Samagotchi::BackgroundThread.start("spec-loop", area: :web, kind: :loop) { nil }
    thread.join

    expect(File.read(path)).to include("loop_ended")
    expect(records.map(&:event)).to eq(["generation_completed"])
  end

  it "writes a generation a plugin cut, with its bundle and reason" do
    feed({ type: :generation_started, iteration: 1 })
    now[0] = 138.4
    feed({ type: :generation_completed, iteration: 1, content_length: 0, thinking_chars: 14_000, finish_reason: "stopped",
           stopped_by: "loop-guard", stop_reason: "its thinking kept repeating itself" },
         { type: :empty_answer_retry, iteration: 1, attempt: 1, of: 1, thinking_chars: 14_000, stopped_by: "loop-guard" })

    expect(records.map { |r| [r.event, r.fields.slice("finish_reason", "stopped_by", "by", "reason", "ms")] }).to eq([
      ["generation_completed", { "finish_reason" => "stopped", "stopped_by" => "loop-guard", "ms" => "38400" }],
      ["generation_stopped", { "by" => "loop-guard", "reason" => "its thinking kept repeating itself", "ms" => "38400" }],
      ["empty_answer_retry", { "stopped_by" => "loop-guard" }]
    ])
  end

  it "logs generation_started at debug only" do
    Samagotchi::Log.configure(path: path, level: :debug)
    feed({ type: :generation_started, iteration: 2, profile: "gemma4", context_window_tokens: 8192 })

    expect(records.first.to_h).to include(level: "DEBUG", event: "generation_started",
                                          fields: { "iteration" => "2", "profile" => "gemma4", "context_window" => "8192" })
  end

  it "times a tool call without its guardrail approval wait, and logs the wait" do
    feed({ type: :tool_call_started, iteration: 1, call_index: 0, tool: "shell" })
    now[0] = 103.0
    feed({ type: :tool_call_completed, iteration: 1, call_index: 0, tool: "shell", output: "ok", waited_ms: 2_800 },
         { type: :tool_call_started, iteration: 1, call_index: 1, tool: "shell" })
    now[0] = 103.5
    feed({ type: :tool_call_completed, iteration: 1, call_index: 1, tool: "shell", output: "ok", waited_ms: 0 })

    expect(records.map { |r| r.fields.slice("ms", "waited_ms") }).to eq([{ "ms" => "200", "waited_ms" => "2800" }, { "ms" => "500" }])
  end

  it "marks a failed tool call" do
    feed({ type: :tool_call_completed, iteration: 1, call_index: 0, tool: "read", output: "[read] Error: no such file" },
         { type: :tool_call_completed, iteration: 1, call_index: 1, tool: "read", output: "[read]\nError: denied" },
         { type: :tool_call_completed, iteration: 1, call_index: 2, tool: "nope", output: "Error: no such tool. Available: read, write" },
         { type: :tool_call_completed, iteration: 1, call_index: 3, tool: "read", output: "[read]\nno Error: here" })

    expect(records.map { |r| r.fields["error"] }).to eq(["true", "true", "true", nil])
  end

  it "says how a call ended with its activity's status, as the session's analytics count it" do
    call = ->(tool, output, status) { { type: :tool_call_completed, iteration: 1, tool: tool, output: output, activity: { status: status } } }
    feed(call.call("execute", "[execute]\nstderr:\nsecret words\nexit: 1", "error"),
         call.call("task_wait", "[task_wait]\nstatus: failed", "error"),
         call.call("execute", "[execute] Error: denied by guardrail (rule no-rm): x", "blocked"),
         call.call("execute", "[execute] Error: command stopped by the user", "stopped"),
         call.call("read", "[read]\nError: no such file", "error"),
         call.call("read", "[read]\nbody", "ok"),
         # The dispatcher raised: no activity (ToolRunner).
         { type: :tool_call_completed, iteration: 1, tool: "read", output: "[read] Error: IOError: x", activity: nil })

    expect(records.map { |r| r.fields.values_at("status", "error") }).to eq([
      ["error", nil], ["error", nil], %w[blocked true], %w[stopped true], %w[error true], [nil, nil], %w[error true]
    ])
    expect(File.read(path)).not_to include("secret words")
  end

  it "writes retries and failures as warnings, with the provider's kind and host" do
    feed({ type: :generation_retrying, iteration: 1, attempt: 1, max_retries: 3, next_delay: 2.0,
           error_class: "Samagotchi::LLM::ProviderError", error_message: "429 Too Many Requests" },
         { type: :turn_failed, error_class: "Samagotchi::LLM::ProviderError", message: "long", error_kind: :rate_limited,
           retryable: true, host: "openrouter", summary: "openrouter: rate limited (429)" })

    expect(records.map { |r| [r.level, r.event, r.fields] }).to eq([
      ["WARN", "generation_retrying", { "iteration" => "1", "attempt" => "1", "max_retries" => "3", "delay_s" => "2.0",
                                        "error" => "Samagotchi::LLM::ProviderError", "msg" => "429 Too Many Requests" }],
      ["WARN", "turn_failed", { "error" => "Samagotchi::LLM::ProviderError", "error_kind" => "rate_limited",
                                "host" => "openrouter", "retryable" => "true", "msg" => "openrouter: rate limited (429)" }]
    ])
  end

  it "names why a too long request is asked again" do
    feed({ type: :generation_retrying, iteration: 2, restarted: true, reason: "context_overflow", status: 400,
           error_class: "Samagotchi::LLM::BadRequest", error_message: "main: HTTP 400: too long" })

    expect(records.map(&:fields)).to eq([{ "iteration" => "2", "reason" => "context_overflow",
                                           "error" => "Samagotchi::LLM::BadRequest", "msg" => "main: HTTP 400: too long" }])
  end

  it "names a turn and a question by the ids their other records use" do
    feed({ type: :turn_enqueued, enqueued_id: "e1", client_id: "web:1", prompt: "queued text" },
         { type: :turn_started, session_id: "s", prompt: "queued text", turn_id: "t1", origin: { client_id: "web:1", enqueued_id: "e1" } },
         { type: :question_requested, pending_question: { id: "q1", question: "private words", options: ["a"] } },
         { type: :question_answered, id: "q1", answer: { text: "a" } })

    expect(records.map { |r| [r.event, r.fields.slice("turn_id", "enqueued_id", "id")] }).to eq([
      ["turn_enqueued", { "enqueued_id" => "e1" }], ["turn_started", { "turn_id" => "t1", "enqueued_id" => "e1" }],
      ["question_requested", { "id" => "q1" }], ["question_answered", { "id" => "q1" }]
    ])
    expect(File.read(path)).not_to include("private words", "queued text")
  end

  it "says of a question that nobody answered what it was and how long it waited" do
    feed({ type: :question_cancelled, id: "q1", reason: "unanswered", kind: "approval", waited_s: 1800 },
         { type: :question_cancelled, id: "q2", reason: "user" })

    expect(records.map(&:fields)).to eq([{ "id" => "q1", "reason" => "unanswered", "kind" => "approval", "waited_s" => "1800" },
                                         { "id" => "q2", "reason" => "user" }])
  end

  it "writes announced events with their ids, not their text, and skips the noisy ones" do
    feed({ type: :turn_enqueued, enqueued_id: "e1", client_id: "tui:1", prompt: "queued text" },
         { type: :command_started, command_id: "c1", client_id: "web:1", line: "!cat a-secret", at: "T1" },
         { type: :command_ran, command_id: "c1", client_id: "web:1", status: :ok, output: "long output", line: "/stats" },
         { type: :recap_ready, recap: "a recap", generation: 3, covered: 12 },
         { type: :guardrail_warning, message: "rules failed to load" },
         { type: :context_status, status: "x" }, { type: :used_memories_updated }, { type: :tool_dispatch_started })

    expect(records.map { |r| [r.event, r.fields] }).to eq([
      ["turn_enqueued", { "enqueued_id" => "e1", "client_id" => "tui:1" }],
      ["command_started", { "command_id" => "c1", "client_id" => "web:1" }],
      ["command_ran", { "command_id" => "c1", "client_id" => "web:1", "status" => "ok" }],
      ["recap_ready", { "chars" => "7", "generation" => "3", "covered" => "12" }],
      ["guardrail_warning", { "msg" => "rules failed to load" }]
    ])
    expect(File.read(path)).not_to include("queued text", "a-secret", "long output", "a recap")
  end

  it "writes a hook's notice with its label, at the notice's level" do
    feed({ type: :hook_notice, hook: "known_names.rb (bundle known-names)", text: "rejected execute: x", level: :info },
         { type: :hook_notice, hook: "turn hook", text: "stopped the turn: y", level: :warn },
         { type: :hook_notice, hook: "source_links.rb (bundle source-links)", text: "sources: a", level: :info,
           fallback_for: :display })

    expect(records.map { |r| [r.level, r.event, r.fields] }).to eq([
      ["INFO", "hook_notice", { "hook" => "known_names.rb (bundle known-names)", "msg" => "rejected execute: x" }],
      ["WARN", "hook_notice", { "hook" => "turn hook", "msg" => "stopped the turn: y" }],
      ["INFO", "hook_notice", { "hook" => "source_links.rb (bundle source-links)", "fallback_for" => "display", "msg" => "sources: a" }]
    ])
  end

  it "writes an answer_display with the display's size and the refs' count, nothing for display: nil without refs" do
    feed({ type: :answer_display, display: "see [JIRA-1](u)" },
         { type: :answer_display, display: "shown", refs: 2 },
         { type: :answer_display, display: nil, refs: 1 },
         { type: :answer_display, display: nil })

    expect(records.map { |r| [r.event, r.fields] }).to eq([
      ["answer_display", { "chars" => "15" }],
      ["answer_display", { "chars" => "5", "refs" => "2" }],
      ["answer_display", { "refs" => "1" }]
    ])
  end

  it "writes a card with its source, id and title, not its body" do
    feed({ type: :card, id: "c1", source: "sample-plugin", title: "Hello", body: "secret body", level: :info,
           actions: [{ label: "Again", command: "/hello again" }] })

    expect(records.map { |r| [r.event, r.fields] }).to eq([
      ["card", { "source" => "sample-plugin", "id" => "c1", "actions" => "1", "msg" => "Hello" }]
    ])
    expect(File.read(path)).not_to include("secret body")
  end

  it "writes a tool call whose output is invalid UTF-8 (any bytes a command printed)" do
    feed({ type: :tool_call_completed, iteration: 1, call_index: 0, tool: "execute",
           output: (+"[execute]\nbad \xFF\xFE bytes").force_encoding(Encoding::UTF_8) })

    expect(records.map { |r| [r.event, r.fields["output_chars"]] }).to eq([%w[tool_call_completed 22]])
  end

  it "never raises into the observer" do
    expect { subscriber.call({ type: :tool_call_completed, output: Object.new }) }.not_to raise_error
    expect { subscriber.call({}) }.not_to raise_error
  end

  describe "on an Engine" do
    around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

    it "is subscribed, so every run_turn leaves a trail with the session's sid" do
      client = test_client
      backend = test_backend
      allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
      allow(backend).to receive(:complete).and_return(
        Samagotchi::LLM::ModelResult.new(text: "done", conversation: [{ role: "model", content: "done" }], exhausted: false,
                                         pending_tool_calls: false, tool_activity: [], canceled: false)
      )
      engine = test_engine(backend, client: client, profile: "gemma4")
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: Dir.pwd)

      engine.run_turn(session, "hi")

      trail = records.select { |r| r.tag == "turn" }
      expect(trail.map(&:event)).to eq(%w[turn_started turn_completed])
      expect(trail.map(&:sid).uniq).to eq([session.id[0, 8]])
      expect(trail.first.fields["session"]).to eq(session.id)
    end
  end
end
