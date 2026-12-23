# frozen_string_literal: true

require "spec_helper"
require "samagotchi/engine"
require "samagotchi/model_switch_effects"
require "samagotchi/context_window"
require "samagotchi/llm_context_override"

RSpec.describe Samagotchi::ModelSwitchEffects do
  let(:adapter) { instance_double(Samagotchi::LLM::OpenAIChat, models_if_fresh: [:listed]) }
  let(:registry) { instance_double(Samagotchi::HostRegistry, env: ENV, entries: {}, adapter_for: adapter) }
  let(:own_thinking) { nil }
  let(:own_context) { nil }
  let(:engine) do
    instance_double(Samagotchi::Engine, thinking_override: own_thinking, llm_context_override: own_context,
                                        host_registry: registry, session: nil)
  end
  let(:answer) { Samagotchi::Thinking::EffortAnswer.new(efforts: %i[low high], why: :not_offered) }
  let(:window) { Samagotchi::ContextWindow::Resolved.new(tokens: 128_000, source: :model_list) }
  let(:client) { instance_double(Samagotchi::Client, cached_server_props: nil) }
  let(:entry) { instance_double(Samagotchi::HostRegistry::HostEntry, api: :openai) }
  let(:target) do
    instance_double(
      Samagotchi::EffectiveModel,
      entry: entry, chat?: true, sampling: {}, client: client, bare: "target", thinking_effort_answer: answer,
      switch_context_window: window, thinking_explained: nil, typed: "target", name: "host:target", registry: registry
    )
  end

  def effects
    described_class.for(engine, target, label: "target")
  end

  it "rewrites an advertised unsupported effort to the nearest offered level" do
    allow(engine).to receive(:thinking_override).and_return(:minimal)

    expect(effects).to eq(["minimal isn't offered by target; your thinking minimal becomes low"])
    expect(effects.changes.first.thinking).to eq(:low)
  end

  it "rewrites off on a model that always thinks to its lowest offered effort" do
    allow(engine).to receive(:thinking_override).and_return(:off)
    allow(target).to receive(:thinking_effort_answer).and_return(
      Samagotchi::Thinking::EffortAnswer.new(efforts: %i[low high], why: :not_offered, mandatory: true)
    )

    expect(effects).to eq(["target always thinks; your thinking off becomes low (its lowest)"])
    expect(effects.changes.first.thinking).to eq(:low)
  end

  it "leaves an unlisted level to the send-time mapping and notice" do
    allow(engine).to receive(:thinking_override).and_return(:minimal)
    allow(target).to receive(:thinking_effort_answer).and_return(
      Samagotchi::Thinking::EffortAnswer.new(efforts: nil, why: :unlisted)
    )

    expect(effects).to be_empty
  end

  it "does not inspect defaults or produce a line when the session has no own values" do
    expect(described_class.for(engine, nil)).to be_empty
  end

  it "caps a session budget at the target window" do
    allow(engine).to receive(:llm_context_override).and_return(
      Samagotchi::LLMContextOverride.new(strategy: [:stale], budget_tokens: 200_000)
    )

    expect(effects).to eq(["your budget 200K becomes 128K, target's window"])
    expect(effects.changes.first.budget_tokens).to eq(128_000)
  end

  it "caps the budget when the session's own thinking already fits" do
    allow(engine).to receive_messages(
      thinking_override: :low, llm_context_override: Samagotchi::LLMContextOverride.new(budget_tokens: 200_000)
    )

    expect(effects).to eq(["your budget 200K becomes 128K, target's window"])
    expect(effects.changes.map(&:thinking)).to eq([nil])
  end

  it "leaves a budget below the target window alone" do
    allow(engine).to receive(:llm_context_override).and_return(
      Samagotchi::LLMContextOverride.new(budget_tokens: 64_000)
    )

    expect(effects).to be_empty
  end

  it "clears session thinking for an explicitly picked alias with its own thinking" do
    allow(engine).to receive(:thinking_override).and_return(:off)
    allow(target).to receive(:typed).and_return("small")
    allow(Samagotchi::SessionModelName).to receive(:alias_thinking).and_return(:high)

    expect(effects).to eq(["session thinking off cleared: small sets high"])
    expect(effects.changes.first.thinking).to eq(:clear)
  end

  it "does not clear an inherited alias's session thinking" do
    allow(engine).to receive(:thinking_override).and_return(:off)
    allow(target).to receive(:typed).and_return("small")
    allow(Samagotchi::SessionModelName).to receive(:alias_thinking).and_return(:high)

    expect(described_class.for(engine, target, explicit: false, label: "target")).to be_empty
  end

  it "applies thinking and budget changes through the session setters" do
    changes = [
      described_class::Change.new(line: "thinking", thinking: :low),
      described_class::Change.new(line: "budget", budget_tokens: 128_000)
    ]
    set = described_class::EffectSet.new(changes.map(&:line), changes)
    engine = Struct.new(:thinking_override, :llm_context_override).new(
      :minimal, Samagotchi::LLMContextOverride.new(strategy: [:stale], budget_tokens: 200_000)
    )

    described_class.apply(engine, set)

    expect(engine.thinking_override).to eq(:low)
    expect(engine.llm_context_override).to have_attributes(strategy: [:stale], budget_tokens: 128_000)
  end

  it "maps off to the lowest effort at send time for a mandatory model" do
    expect(Samagotchi::Thinking.sent_level(:off, %i[low high], mandatory: true)).to eq(:low)
  end

  it "degrades an empty effect set when resolved-target construction fails" do
    session = double(thinking: :low, llm_context: nil)
    failing_registry = double
    allow(failing_registry).to receive(:resolve).and_raise("resolver boom")
    ref = Samagotchi::ModelRef.new(typed: "a", host_name: "main", id: "b", alias_name: "a", alias_host: nil)

    result = described_class.for_session(session, "a", registry: failing_registry, resolved_ref: ref)

    expect(result).to eq([])
  end
end
