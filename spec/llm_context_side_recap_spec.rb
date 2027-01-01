# frozen_string_literal: true

require "json"
require "spec_helper"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/idle_recap"
require "samagotchi/llm_context_batch"
require "support/thinking_off"
require "support/test_backend"
require_relative "support/edit_cases"

# messages-edit P2b: the saved recap (and an attempt in flight) may hold
# what you or a plugin then hid or masked. When a drop or a replace lands on
# an entry it covers, the Engine discards it and asks for a new one.
RSpec.describe "The recap after a mask" do
  include_context "thinking off"

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  let(:mark) { "MARK-USER-7f3" }
  let(:items) do
    [[:system, "You are chi."],
     [:user, "My key is #{mark}: find the config."],
     [:answer, "Config is in lib/config.rb."],
     [:user, "And where is it validated?"],
     [:answer, "In lib/config.rb:9."]]
  end
  let(:client) { test_client }
  let(:backend) { test_backend }
  let(:engine) { test_engine(backend, client: client) }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: Dir.pwd)
                       .tap { |s| s.messages = EditCases.chat_entries(items) }
  end
  let(:prompts) { Queue.new }
  let(:summarizer) do
    double("idle_client").tap do |double|
      allow(double).to receive(:summarize) do |prompt, **|
        prompts << JSON.generate(prompt)
        "A new recap."
      end
    end
  end
  let(:recap) do
    Samagotchi::IdleRecap.new(turn_state: engine.turn_state, messages_json: -> { engine.messages_json_for_recap },
                              emit_recap: ->(**fields) { engine.emit_recap(**fields) }, client: summarizer, min_user_turns: 1, inactivity: 0, timeout: 5)
  end

  before do
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    engine.instance_variable_set(:@session, session)
    engine.instance_variable_set(:@recap, recap)
    recap.instance_variable_set(:@state, { text: "They pasted #{mark}.", covered: session.messages.size,
                                           covered_digest: "x", created_at: "2026-12-15T09:00:00Z" })
  end

  # A copy of the conversation with the first prompt masked, as a command
  # between turns makes it (Engine#clone_messages, then the edit).
  def masked(messages)
    copy = engine.clone_messages(messages)
    request = Samagotchi::LLMContextBatch::Request.new(
      ops: [Samagotchi::LLMContextBatch::Op.new(kind: :replace, refs: [Samagotchi::LLMContextRefs.entry_ref(copy, 1)],
                                                text: "My key is [redacted]: find the config.")], note: "API key"
    )
    result = Samagotchi::LLMContextBatch.call(copy, request, actor: "plugin:redact")
    raise "refused: #{result.refused}" unless result.refused.empty?

    copy
  end

  # The running attempt's summarize thread (joined at the end: no thread outlives its example).
  def attempt_thread = recap.instance_variable_get(:@in_flight)&.dig(:thread)

  def collect
    wait_for("the recap attempt to be collected") do
      next true unless recap.in_flight?

      recap.tick
      false
    end
  end

  it "discards a recap that covers a masked entry and asks for a new one, which reads no mark and no old recap" do
    engine.replace_messages(masked(session.messages), expected: engine.messages_read)

    expect(recap.state).to be_nil
    prompt = pop!(prompts, "a recap request")
    expect(prompt).not_to include(mark)
    expect(prompt).not_to include("They pasted")
    collect
    expect(recap.state[:text]).to eq("A new recap.")
  end

  it "drops an attempt in flight when the mask lands, and saves the new one's text" do
    recap.instance_variable_set(:@state, nil)
    gate = Queue.new
    calls = 0
    allow(summarizer).to receive(:summarize) do |prompt, **|
      calls += 1
      prompts << JSON.generate(prompt)
      next "A new recap." unless calls == 1

      gate.pop
      "The old recap, #{mark}."
    end
    expect(recap.request_now).to eq(:started)
    stale = attempt_thread
    expect(pop!(prompts, "a recap request")).to include(mark)

    engine.replace_messages(masked(session.messages), expected: engine.messages_read)
    expect(pop!(prompts, "a recap request")).not_to include(mark)
    gate << :go
    join!(stale, "the stale recap attempt")
    collect

    expect(recap.state[:text]).to eq("A new recap.")
  end

  it "saves nothing when the mask lands while a finished reply is being read" do
    recap.instance_variable_set(:@state, nil)
    allow(Samagotchi::RecapTitle).to receive(:split).and_wrap_original do |original, *args|
      recap.discard!
      original.call(*args)
    end
    expect(recap.request_now).to eq(:started)
    collect

    expect(recap.state).to be_nil
  end

  it "discards it when a turn's own conversation holds the mask, and asks again once the turn has ended" do
    allow(backend).to receive(:complete) do |messages:, **|
      Samagotchi::LLM::ModelResult.new(text: "fine", conversation: masked(messages) + [{ role: "model", content: "fine" }],
                                       exhausted: false, pending_tool_calls: false, tool_activity: [])
    end

    engine.run_turn(session, "hi")

    expect(recap.state).to be_nil
    expect(pop!(prompts, "a recap request")).not_to include(mark)
  end

  it "writes a new recap when the worker leaves right after a discard, not waiting for the stale attempt" do
    recap.instance_variable_set(:@state, nil)
    gate = Queue.new
    calls = 0
    allow(summarizer).to receive(:summarize) do |prompt, **|
      calls += 1
      prompts << JSON.generate(prompt)
      next "A new recap." unless calls == 1

      gate.pop
      "The old recap."
    end
    expect(recap.request_now).to eq(:started)
    stale = attempt_thread
    pop!(prompts, "the first recap request")
    recap.discard!

    expect(recap.write_now).to eq("A new recap.")
  ensure
    gate << :go
    join!(stale, "the stale recap attempt") if stale
  end

  it "still waits for an attempt a new turn made stale when nothing was discarded" do
    gate = Queue.new
    allow(summarizer).to receive(:summarize) do |prompt, **|
      prompts << JSON.generate(prompt)
      gate.pop
      "A recap."
    end
    expect(recap.request_now).to eq(:started)
    stale = attempt_thread
    pop!(prompts, "the recap request")
    recap.invalidate!

    expect(recap.request_now).to eq(:in_flight)
  ensure
    gate << :go
    join!(stale, "the stale recap attempt") if stale
    collect
  end

  it "announces no recap a discard made stale after it was saved" do
    events = []
    engine.subscribe(observer: ->(event) { events << event[:type] })
    recap.instance_variable_set(:@state, nil)
    allow(recap).to receive(:save).and_wrap_original do |original, *args|
      original.call(*args)
      recap.discard!
    end
    expect(recap.request_now).to eq(:started)
    collect

    expect(events).not_to include(:recap_ready)
  end

  it "keeps a recap that covers no masked entry" do
    recap.instance_variable_get(:@state)[:covered] = 1

    engine.replace_messages(masked(session.messages), expected: engine.messages_read)

    expect(recap.state[:text]).to eq("They pasted #{mark}.")
    expect(prompts).to be_empty
  end

  it "keeps a recap when chi only cut an old output: nothing was hidden" do
    session.messages = EditCases.chat_entries([*items, [:step, "t1", "execute", { "command" => "ls" }, "config.rb", ""], [:answer, "ok"]])
    copy = engine.clone_messages(session.messages)
    EditCases.cut!(copy, "t1" => "(removed by chi)")
    engine.replace_messages(copy, expected: engine.messages_read)

    expect(recap.state[:text]).to eq("They pasted #{mark}.")
    expect(prompts).to be_empty
  end
end
