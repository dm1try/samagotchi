# frozen_string_literal: true

require "samagotchi/llm_context_pass"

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
end
