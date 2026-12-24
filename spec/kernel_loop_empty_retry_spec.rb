# frozen_string_literal: true

require "samagotchi/kernel_loop"
require_relative "support/test_kernel"
require "samagotchi/model_profile"

# The native loop's empty-answer retry (EmptyAnswerRetry): the empty
# generation (with its thinking) is dropped, a hidden nudge goes on the tail
# and the model is asked again, at 0.6 unless a temperature is configured.
RSpec.describe Samagotchi::KernelLoop, "empty answer retry" do
  subject(:kernel) { described_class.new(client: client, profile: Samagotchi::ModelProfile.qwen36) }

  let(:client) { instance_double(Samagotchi::Client) }
  let(:nudge) { Samagotchi::TurnNote.empty_retry }
  let(:events) { [] }

  def script(*responses)
    calls = []
    allow(client).to receive(:complete) do |prompt, **kwargs|
      calls << { prompt: prompt, sampling: kwargs[:sampling] }
      responses.length > 1 ? responses.shift : responses.first
    end
    calls
  end

  # The run's settings: the kernel's own, as a spec changes them (#use_settings).
  def settings = @settings ||= kernel.tool_host.turn_settings
  def use_settings(**) = @settings = settings.with(**)

  def run(**options)
    kernel.run([{ role: "user", content: "hi" }], on_stream_event: ->(e) { events << e },
                                                  context: run_context(settings: settings, tools: kernel.tool_host.tools), **options)
  end

  it "drops the empty generation, nudges and answers in the same turn" do
    calls = script("<think>Let me write the reply. Let me write the reply.</think>", "PONG")

    result = run

    expect(result.output).to eq("PONG")
    expect(result.conversation).to eq([{ role: "user", content: "hi" }, nudge, { role: "model", content: "PONG", at: message_at }])
    expect(calls[1][:prompt]).to include(nudge[:content])
    expect(calls[1][:prompt]).not_to include("Let me write the reply")
    expect(calls.map { |c| c[:sampling] }).to eq([nil, { temperature: 0.6 }])
    expect(events.find { |e| e[:type] == :empty_answer_retry }).to include(iteration: 1, attempt: 1, of: 1)
  end

  it "keeps a configured temperature for the retry" do
    use_settings(sampling: { temperature: 0.2 })
    calls = script("", "PONG")

    run

    expect(calls.map { |c| c[:sampling] }).to eq([{ temperature: 0.2 }, { temperature: 0.2 }])
  end

  it "keeps the empty-retry sampling across a drop's ask-again" do
    # The empty nudge arms the 0.6 retry sampling once; the next
    # generation's drop-restart must still carry it (as ChatLoop does per
    # step), not drop it on the retry.
    calls = []
    step = 0
    allow(client).to receive(:complete) do |prompt, **kwargs|
      calls << { prompt: prompt, sampling: kwargs[:sampling] }
      case (step += 1)
      when 1
        # gen 1: empty -> nudges (arms the 0.6)
        ""
      when 2
        # gen 2, first attempt: streams, then drops
        kwargs[:on_chunk]&.call(content: "thinking", payload: {})
        raise Samagotchi::LLM::RetryExhausted.new(attempts: 1, last_error: Net::ReadTimeout.new, label: "llama.cpp")
      else
        kwargs[:on_chunk]&.call(content: "PONG", payload: {})
        "PONG"
      end
    end

    loop = described_class.new(client: client, profile: Samagotchi::ModelProfile.qwen36, sleeper: ->(_s) {})
    events = []
    result = loop.run([{ role: "user", content: "hi" }], on_stream_event: ->(e) { events << e })

    expect(result.output).to eq("PONG")
    expect(calls.map { |c| c[:sampling] }).to eq([nil, { temperature: 0.6 }, { temperature: 0.6 }])
  end

  it "ends with no answer after the retry is used up: no empty generation, no spent nudge" do
    script("<think>first</think>", "<think>second</think>")

    result = run

    expect(result.output).to eq("")
    expect(result).to be_empty_answer
    # An empty model message would go to the next prompt as an empty
    # assistant turn (earlier thinking is stripped there).
    expect(result.conversation).to eq([{ role: "user", content: "hi" }])
    # What the UIs draw the turn's steps from.
    expect(result.empty_steps).to eq([{ role: "model", content: "<think>first</think>", at: message_at },
                                      { role: "model", content: "<think>second</think>", at: message_at }])
    expect(result.empty_retries).to eq(1)
  end

  it "ends cancelled, asking nothing more, when a Stop lands on the empty reply" do
    controller = Samagotchi::CancellationController.new
    calls = []
    allow(client).to receive(:complete) do |prompt, **_kwargs|
      calls << prompt
      controller.cancel!(:user)
      "<think>Nothing to say.</think>"
    end

    result = run(cancel_controller: controller)

    expect(calls.size).to eq(1)
    expect(result).to be_canceled
    expect(result).not_to be_empty_answer
    expect(result.conversation.map { |m| m[:role] }).to eq(["user"])
  end

  it "does nothing with retry.empty_answer 0" do
    ENV["SAMAGOTCHI_RETRY_EMPTY_ANSWER"] = "0"
    calls = script("", "late")

    result = run
    expect(result.output).to eq("")
    expect(result.empty_retries).to eq(0)
    expect(result.empty_steps).to eq([{ role: "model", content: "", at: message_at }])
    expect(calls.length).to eq(1)
  ensure
    ENV.delete("SAMAGOTCHI_RETRY_EMPTY_ANSWER")
  end

  describe "an empty answer cut at a length stop" do
    # Streams +text+, then a last payload with +finish_reason+ and the
    # server's counts, as Client does.
    def script_stop(*steps)
      calls = []
      allow(client).to receive(:context_window).and_return(1_000)
      allow(client).to receive(:complete) do |prompt, on_chunk: nil, **kwargs|
        calls << { prompt: prompt, sampling: kwargs[:sampling] }
        text, finish_reason, used = steps.length > 1 ? steps.shift : steps.first
        on_chunk&.call(content: text, payload: { "content" => text })
        on_chunk&.call(content: "", payload: { "stop" => true, "tokens_evaluated" => used - 10, "tokens_predicted" => 10 },
                       finish_reason: finish_reason)
        text
      end
      calls
    end

    it "is not retried when the context is full, and says why on the events" do
      allow(Samagotchi::Log).to receive(:info)
      calls = script_stop(["<think>loop</think>", "length", 950], ["late", "stop", 960])

      result = run

      expect(calls.length).to eq(1)
      expect(result.output).to eq("")
      expect(events.map { |e| e[:type] }).not_to include(:empty_answer_retry)
      expect(events.find { |e| e[:type] == :generation_completed }).to include(finish_reason: "length")
      expect(Samagotchi::Log).to have_received(:info).with(:turn, "empty_answer_not_retried", iteration: 1, why: "context full")
    end

    it "is retried with room left (a thinking loop cut by the output cap)" do
      calls = script_stop(["<think>loop</think>", "length", 500], ["PONG", "stop", 520])

      expect(run.output).to eq("PONG")
      expect(calls.length).to eq(2)
      expect(events.find { |e| e[:type] == :empty_answer_retry }).to include(finish_reason: "length")
    end

    it "is retried when the server names no finish reason" do
      calls = script_stop(["<think>loop</think>", nil, 950], ["PONG", nil, 960])

      expect(run.output).to eq("PONG")
      expect(calls.length).to eq(2)
    end
  end

  it "lets queued input go in place of the nudge" do
    calls = script("", "answered")
    queue = [[], ["user line"], []]

    result = run(pending_input: -> { queue.shift || [] })

    expect(result.output).to eq("answered")
    expect(result.conversation.map { |m| m[:content] }).to eq(["hi", "user line", "answered"])
    expect(calls.length).to eq(2)
    expect(events.map { |e| e[:type] }).not_to include(:empty_answer_retry)
  end

  it "runs the Qwen incomplete-tool-call recovery first, uncounted" do
    calls = script("<tool_call><function=execute><parameter=command>true", "</parameter></function></tool_call>", "", "done")

    result = run(max_iterations: 6)

    expect(result.output).to eq("done")
    expect(calls[1][:prompt]).to include("Continue the previous assistant message")
    expect(events.count { |e| e[:type] == :empty_answer_retry }).to eq(1)
  end
end
