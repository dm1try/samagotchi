# frozen_string_literal: true

require "samagotchi/llm_context_pass"
require "samagotchi/llm_context_cut"
require "samagotchi/llm/errors"

RSpec.describe Samagotchi::LLMContextPass do
  let(:window) { Samagotchi::ContextWindow::Resolved.new(tokens: 1_000, source: :config) }
  let(:conversation) { [{ role: "user", content: "go" }] }
  let(:context) { Samagotchi::ContextStatus.new }
  let(:events) { [] }
  let(:overflow) { Samagotchi::LLMContextOverflow.new }
  let(:outcomes) { [] }
  let(:asked) { [] }
  let(:applied) { Samagotchi::LLMContextApply::Outcome.none.with(applied: [:edit]) }
  let(:pass) do
    described_class.new(conversation, context, overflow: overflow, emit: ->(event) { events << event },
                                               apply: lambda { |_conversation, **options|
                                                 asked << options
                                                 outcomes.shift || Samagotchi::LLMContextApply::Outcome.none
                                               })
  end

  def measure(chars) = described_class::Measure.new(chars: chars, image_tokens: 0, prompt: "p#{chars}")

  it "measures once and says how full the window is when nothing is applied" do
    measured = 0
    result = pass.prepare(iteration: 2, window: window) { measure(400).tap { measured += 1 } }

    expect([measured, result.prompt]).to eq([1, "p400"])
    expect(asked.first).to include(prompt_chars: 400, window: window, image_tokens: 0)
    expect(events).to match([a_hash_including(type: :context_status, iteration: 2, usage: a_hash_including(estimated_used_tokens: 100))])
  end

  it "measures again after an applied batch, and after the model's line, which goes on the tail" do
    outcomes << applied
    sizes = [2_000, 1_800, 1_900]
    result = pass.prepare(iteration: 1, window: window) { measure(sizes.shift) }

    expect(result.prompt).to eq("p1900")
    expect(events.first[:usage]).to include(estimated_used_tokens: 450)
    expect(conversation.last[:content]).to start_with("[CONTEXT: about 45%")
  end

  it "applies without an estimate when the window isn't known" do
    outcomes << applied
    sizes = [2_000, 1_800]

    expect(pass.prepare(iteration: 1, window: nil) { measure(sizes.shift) }.prompt).to eq("p1800")
    expect([events, conversation.size]).to eq([[], 1])
  end

  describe "chi's own cut" do
    let(:cuts) { [] }
    let(:answers) { [] }
    let(:budget) { nil }
    let(:trigger) do
      Samagotchi::LLMContextCut::Trigger.new(budget: budget) do |_conversation, **options|
        cuts << options
        answers.shift.tap { |made| conversation << { role: "system", kind: "context", content: "[CONTEXT: cut" } if made }
      end
    end
    let(:error) { Samagotchi::LLM::BadRequest.new("too long", host: "main", status: 400, context_overflow: true) }
    let(:pass) do
      described_class.new(conversation, context, overflow: overflow, emit: ->(event) { events << event }, cut: trigger,
                                                 apply: ->(*, **) { outcomes.shift || Samagotchi::LLMContextApply::Outcome.none })
    end

    def prepare(*sizes, window: self.window, **) = pass.prepare(iteration: 1, window: window, **) { measure(sizes.size > 1 ? sizes.shift : sizes.first) }

    it "asks for none under the limit, and cuts at it: 800 of 1,000 tokens, then measures again" do
      answers << true
      expect([prepare(3_196).prompt, cuts.size]).to eq(["p3196", 0])

      expect(prepare(3_200, 800).prompt).to eq("p800")
      expect(cuts).to match([a_hash_including(limit: Samagotchi::LLMContextCut::Limit.new(tokens: 800, why: :window), size: 800,
                                              window: 1_000, refused: false, iteration: 1)])
      expect(events.last[:usage]).to include(estimated_used_tokens: 200)
    end

    it "takes what the cut freed off the server's count" do
      context.capture({ "usage" => { "prompt_tokens" => 900, "completion_tokens" => 1 } })
      context.generation_done(context.server_usage, prompt_chars: 3_600, image_tokens: 0, window: window)
      answers << true
      prepare(3_600, 1_600)
      expect(events.last[:usage]).to include(estimated_used_tokens: 400)
    end

    it "lets the waiting edits go first, and cuts only what is still over" do
      outcomes << applied
      expect([prepare(4_000, 2_000).prompt, cuts]).to eq(["p2000", []])
    end

    it "doesn't cut a request asked again" do
      expect([prepare(4_000, line: false).prompt, cuts]).to eq(["p4000", []])
    end

    it "has no limit when the window is a guess or unknown" do
      guess = Samagotchi::ContextWindow::Resolved.new(tokens: 1_000, source: :default)
      [guess, nil].each { |unknown| prepare(40_000, window: unknown) }
      expect(cuts).to be_empty
    end

    context "with a budget" do
      let(:budget) { 500 }

      it "cuts at it, without a window too" do
        answers.push(true, true)
        prepare(2_000, 800)
        prepare(2_000, 800, window: nil)
        expect(cuts.map { |options| options[:limit] }).to eq([Samagotchi::LLMContextCut::Limit.new(tokens: 500, why: :budget)] * 2)
      end
    end

    it "logs a hold once when it starts, and again after the context fell under the limit" do
      [3_200, 3_300, 100, 3_200].each { |chars| prepare(chars) }
      expect(cuts.map { |options| options[:log_hold] }).to eq([true, false, true])
    end

    it "cuts after a refusal and has the step asked again, once per call, with no limit needed" do
      answers.push(true, false)
      prepare(400, window: nil)
      expect(pass.after_overflow(error, iteration: 1)).to be(true)
      expect(cuts).to match([a_hash_including(limit: nil, size: 100, window: nil, refused: true, iteration: 1)])
      expect(events.last).to include(type: :generation_retrying, reason: "context_overflow")

      events.clear
      expect([pass.after_overflow(error, iteration: 2), events]).to eq([false, []])
    end

    it "asks again when only the waiting edits went in" do
      prepare(400)
      outcomes << applied
      expect(pass.after_overflow(error, iteration: 1)).to be(true)
    end

    # The flag outlives a rolled back turn; the next one is short again.
    it "doesn't read the pending overflow flag: a short request after a refusal isn't cut" do
      overflow.note!(error)
      prepare(400)
      expect(cuts).to be_empty
    end

    context "when off" do
      let(:trigger) { nil }

      it "measures nothing for it, before a request or after a refusal" do
        expect(context).not_to receive(:prompt_size)
        prepare(4_000)
        expect(pass.after_overflow(error, iteration: 1)).to be(false)
      end
    end
  end
end
