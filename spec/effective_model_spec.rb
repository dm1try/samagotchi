# frozen_string_literal: true

require "json"
require "samagotchi/effective_model"
require "samagotchi/engine"
require "samagotchi/session"
require_relative "support/fake_provider_server"
require_relative "support/effective_model_configs"

RSpec.describe Samagotchi::EffectiveModel do
  include_context "effective model configs"

  def choice(model, typed = model) = Samagotchi::ModelChoice.new(name: model, typed: typed)

  def thought_conversation = [{ role: "user", content: "hi" }, { role: "model", content: "hello", thinking: "they greet me" }]

  # The settings as the Engine's readers give them, and as an EffectiveModel
  # of the same choice does.
  def engine_view(engine)
    {
      chat: engine.chat_model?, sampling_summary: engine.sampling_summary,
      thinking_explained: engine.thinking_explained(own: :low)&.summary, thinking_cache_cost: engine.thinking_cache_cost,
      reasoning_history_summary: engine.reasoning_history_summary,
      reasoning_history_explained: engine.reasoning_history_explained(native: true, own: :drop)&.summary,
      reasoning_history_cache_cost: engine.reasoning_history_cache_cost(:drop, :all),
      steer_cut_after_explained: engine.steer_cut_after_explained, llm_context: engine.llm_context_explained&.resolved&.to_h,
      served_expected_by: engine.served_expected_by("gpt-x-0613"), served: engine.served_model,
      prompt_served: engine.model_identity.served, profile: engine.profile_resolution.label,
      window_setting: engine.send(:turn_window_setting)&.to_h, price: engine.send(:turn_price)&.to_h,
      turn_sampling: engine.turn_sampling, turn_thinking: engine.turn_thinking,
      vision: engine.turn_vision(engine.session).capability
    }
  end

  def model_view(model, engine)
    {
      chat: model.chat?, sampling_summary: model.sampling_summary,
      thinking_explained: model.thinking_explained(own: :low)&.summary,
      thinking_cache_cost: model.thinking_cache_cost { engine.profile },
      reasoning_history_summary: model.reasoning_history_summary(own: nil),
      reasoning_history_explained: model.reasoning_history_explained(native: true, own: :drop)&.summary,
      reasoning_history_cache_cost: model.reasoning_history_cache_cost(:drop, :all, conversation: thought_conversation),
      steer_cut_after_explained: model.steer_cut_after_explained, llm_context: model.llm_context_explained({})&.resolved&.to_h,
      served_expected_by: model.served_expected_by("gpt-x-0613"), served: model.served_from_props(model.registry.bare_name(model.name)),
      prompt_served: model.prompt_served, profile: model.profile_resolution.label,
      window_setting: model.window_setting&.to_h, price: model.price&.to_h,
      turn_sampling: model.sampling, turn_thinking: model.thinking(own: nil),
      vision: model.vision_support(engine.profile)
    }
  end

  EffectiveModelConfigs::ROWS.each do |row, model|
    it "reads each setting as the Engine's readers do on the #{row} config" do
      engine = Samagotchi::Engine.new(host_registry: registry, model_name: model)
      engine.session = Samagotchi::Session.new_session(mode: "assist", model_name: model, working_directory: project)
      engine.session.messages = thought_conversation
      effective = described_class.of(registry, choice(engine.effective_model_name, engine.typed_model_name))
      effective.context_window

      expect(model_view(effective, engine)).to eq(engine_view(engine))
      expect([effective.ref, effective.bare, effective.host_name])
        .to eq([engine.effective_model_ref, engine.bare_model_name(model), engine.stats_snapshot[:price_host]])
      expect(effective.context_window.to_h).to eq(engine.stats_snapshot[:context].slice(:window_tokens, :window_source)
                                                    .then { |w| { tokens: w[:window_tokens], source: w[:window_source]&.to_sym } })
    end
  end

  it "looks a models: entry up under the name typed first, then what it became" do
    effective = described_class.of(registry, choice("main:gemma-x", "splash"))

    expect(effective.names).to eq(%w[splash main:gemma-x gemma-x])
    expect(effective.thinking_explained(own: nil).summary).to eq(level: "off", source: "models: splash", own: nil)
    expect(effective.thinking(own: :high)).to eq(:high)
  end

  it "reads fresh and settled effort answers without listing, and keeps unknown before any answer" do
    entry = registry.find_entry("oai")
    adapter = registry.adapter_for(entry)
    info = Samagotchi::LLM::ModelInfo.new(
      id: "GPT-X", context_window: nil, supports_tools: nil,
      raw: { "reasoning" => { "supported_efforts" => %w[max low], "default_effort" => "high" } }
    )
    allow(adapter).to receive(:list_models).and_raise("unexpected model-list GET")
    effective = described_class.of(registry, choice("oai:gpt-x"))

    expect(effective.thinking_explained(own: nil).summary).to eq(level: "off", source: "models: gpt-x", own: nil)
    expect(adapter.context_window(model: "gpt-x")).to be_nil
    expect(effective.thinking_explained(own: nil).summary).to include(
      levels: %w[off low medium high],
      runs_at: { "minimal" => "low", "xhigh" => "high", "max" => "high" },
      why: "failed"
    )

    adapter.store_models!([info])
    summary = effective.thinking_explained(own: nil).summary
    expect(summary).to include(levels: %w[off low max], model_default: "high",
                               runs_at: { "minimal" => "low", "medium" => "low", "high" => "max", "xhigh" => "max" },
                               why: "not_offered")
    adapter.settle_efforts("gpt-x", server: false)
    expect(effective.thinking_explained(own: nil).summary).to eq(summary)
    expect(adapter).to have_received(:list_models).once
  end

  it "knows a switch's window from the adapter's fresh list, else from the config, without a request" do
    adapter = registry.adapter_for(registry.find_entry("oai"))
    allow(adapter).to receive(:list_models).and_raise("unexpected model-list GET")
    effective = described_class.of(registry, choice("oai:gpt-x"))

    expect(effective.switch_context_window).to eq(effective.window_setting)
    adapter.store_models!([Samagotchi::LLM::ModelInfo.new(id: "GPT-X", context_window: 77_000, supports_tools: nil, raw: {})])
    expect(effective.switch_context_window).to eq(77_000)
  end

  it "lets a server window settle unknown over the adapter's fresh list" do
    entry = registry.find_entry("oai")
    adapter = registry.adapter_for(entry)
    adapter.store_models!([
      Samagotchi::LLM::ModelInfo.new(id: "gpt-x", context_window: nil, supports_tools: nil,
                                     raw: { "reasoning" => { "supported_efforts" => ["max"] } })
    ])
    effective = described_class.of(registry, choice("oai:gpt-x"))

    expect(effective.thinking_explained(own: nil).summary[:levels]).to eq(%w[off max])
    adapter.settle_efforts("gpt-x", server: true)
    summary = effective.thinking_explained(own: nil).summary
    expect(summary).to include(levels: %w[off low medium high], why: "unlisted")
    expect(summary).not_to have_key(:model_default)
  end

  it "prefers an exact id when reading an unsettled model's fresh effort answer" do
    adapter = registry.adapter_for(registry.find_entry("oai"))
    adapter.store_models!([
      Samagotchi::LLM::ModelInfo.new(id: "GPT-X", context_window: nil, supports_tools: nil,
                                     raw: { "reasoning" => { "efforts" => ["low"] } }),
      Samagotchi::LLM::ModelInfo.new(id: "gpt-x", context_window: nil, supports_tools: nil,
                                     raw: { "reasoning" => { "efforts" => ["max"], "default" => "max" } })
    ])
    effective = described_class.of(registry, choice("oai:gpt-x"))

    expect(effective.thinking_effort_answer).to have_attributes(efforts: [:max], default_effort: :max)
  end

  it "builds a saved session's from its model and the name it was typed as, the default for a blank one" do
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "main:gemma-x", working_directory: project)
    session.model_typed = "splash"
    blank = Samagotchi::Session.new_session(mode: "assist", model_name: "", working_directory: project)

    expect(described_class.of_session(session, registry: registry))
      .to have_attributes(name: "main:gemma-x", typed: "splash", host_name: "main", bare: "gemma-x")
    expect(described_class.of_session(blank, registry: registry)).to have_attributes(name: "box:qwen-small", typed: "box:qwen-small")
  end

  it "raises as HostRegistry#resolve does when it can't be built" do
    allow(registry).to receive(:resolve).and_raise(RuntimeError, "registry broken")

    expect { described_class.of(registry, choice("box:qwen-small")) }.to raise_error(RuntimeError, "registry broken")
  end

  # A setting that fails once the model resolved gives the fallback the
  # Engine has always given for it.
  it "gives each setting's fallback when its own resolution fails" do
    effective = described_class.of(registry, choice("oai:gpt-x"))
    [Samagotchi::SamplingSettings, Samagotchi::Thinking, Samagotchi::ReasoningHistory, Samagotchi::SteerCutAfter,
     Samagotchi::LLMContextStrategy, Samagotchi::ServedModel].each do |mod|
      %i[for summary resolve explain cache_cost expected_by from_props].each do |name|
        allow(mod).to receive(name).and_raise(RuntimeError, "setting broken") if mod.respond_to?(name)
      end
    end
    allow(Samagotchi::ContextWindow).to receive(:setting).and_raise(RuntimeError, "setting broken")
    allow(registry).to receive(:adapter_for).and_raise(RuntimeError, "adapter broken")
    allow(effective.entry).to receive(:models).and_raise(RuntimeError, "models broken")

    expect([effective.sampling, effective.sampling_summary, effective.thinking(own: nil), effective.thinking_explained(own: nil),
            effective.reasoning_history(own: nil), effective.reasoning_history_explained(own: nil),
            effective.reasoning_history_summary(own: nil), effective.reasoning_history_cache_cost(:drop, :all, conversation: []),
            effective.steer_cut_after_explained, effective.llm_context_explained({}), effective.llm_context_layers({}),
            effective.window_setting, effective.context_window, effective.price, effective.served_from_props("gpt-x"),
            effective.served_expected_by("x"), effective.prompt_served, effective.vision_adapter])
      .to eq([Samagotchi::SamplingSettings::EMPTY, nil, Samagotchi::Thinking::DEFAULT, nil, Samagotchi::ReasoningHistory::DEFAULT,
              nil, nil, nil, [Samagotchi::SteerCut.cut_after, "steer.cut_after"], nil, [], nil, nil, nil, [nil, nil], nil, nil, nil])
  end

  describe "the log lines its fallbacks leave" do
    let(:lines) { [] }

    before do
      %i[warn debug].each do |level|
        allow(Samagotchi::Log).to receive(level).and_wrap_original do |original, tag, event, **fields|
          lines << [level, tag, event, fields.slice(:model, :model_configured, :model_unknown, :error)] if tag == :model && event.to_s.end_with?("_unresolved", "_failed")
          original.call(tag, event, **fields)
        end
      end
    end

    it "warns once per process when the effective model stops resolving, whatever reads it, then logs at debug" do
      engine = Samagotchi::Engine.new(host_registry: registry, model_name: "box:qwen-small")
      engine.session = Samagotchi::Session.new_session(mode: "assist", model_name: "box:qwen-small", working_directory: project)
      engine.profile_resolution
      allow(registry).to receive(:resolve).and_raise(RuntimeError, "registry broken")

      3.times { engine.session_state_snapshot }
      fallbacks = [engine.thinking_explained, engine.turn_sampling, engine.steer_cut_after]

      expect(fallbacks).to eq([nil, Samagotchi::SamplingSettings::EMPTY, Samagotchi::SteerCut.cut_after])
      expected = { model: nil, model_configured: "box:qwen-small", model_unknown: true, error: "RuntimeError" }
      expect(lines.first).to eq([:warn, :model, "effective_model_unresolved", expected])
      expect(lines.drop(1).map(&:first).uniq).to eq([:debug])
      expect(lines.size).to eq(6)
    end

    it "warns once per setting, model and error class when a setting fails on a resolved model" do
      effective = described_class.of(registry, choice("oai:gpt-x"))
      allow(Samagotchi::SamplingSettings).to receive(:for).and_raise(ArgumentError, "bad sampling")
      allow(Samagotchi::Thinking).to receive(:resolve).and_raise(ArgumentError, "bad thinking")

      2.times { effective.sampling }
      effective.thinking(own: nil)
      described_class.of(registry, choice("box:qwen-small")).sampling

      expect(lines).to eq([[:warn, :model, "sampling_unresolved", { model: "gpt-x", model_configured: "oai:gpt-x", error: "ArgumentError" }],
                           [:debug, :model, "sampling_unresolved", { model: "gpt-x", model_configured: "oai:gpt-x", error: "ArgumentError" }],
                           [:warn, :model, "thinking_unresolved", { model: "gpt-x", model_configured: "oai:gpt-x", error: "ArgumentError" }],
                           [:warn, :model, "sampling_unresolved", { model: "qwen-small", model_configured: "box:qwen-small", error: "ArgumentError" }]])
    end

    it "logs an alias note that fails, and keeps the plain summary" do
      engine = Samagotchi::Engine.new(host_registry: registry, model_name: "splash")
      allow(registry).to receive(:alias_note).and_raise(RuntimeError, "aliases broken")
      error = Samagotchi::LLM::ProviderError.new("boom", host: "main")

      expect(engine.failure_summary(error)).to eq(error.summary)
      expect(lines).to eq([[:warn, :model, "alias_note_failed", { model: nil, model_configured: "splash", model_unknown: true, error: "RuntimeError" }]])
    end
  end

  it "names only the model, its typed name and host when inspected (never the registry or a client)" do
    effective = described_class.of(registry, choice("main:gemma-x", "splash"))

    expect(effective.inspect).to eq('#<Samagotchi::EffectiveModel "main:gemma-x" typed="splash" host="main">')
    expect(effective).to be_frozen
  end

  # The torn read P0's thread smoke tolerated: #switch_model! now swaps the
  # name and the typed name as one ModelChoice.
  it "never pairs one model's name with the other's typed name for a reader on another thread" do
    engine = Samagotchi::Engine.new(host_registry: registry, model_name: "box:qwen-small")
    engine.session = Samagotchi::Session.new_session(mode: "assist", model_name: "box:qwen-small", working_directory: project)
    legit = [{ level: "medium", source: "models: fast", own: nil }, { level: "high", source: "models: gemma-x", own: nil }]
    engine.switch_model!("box:qwen-small", typed: "fast")
    stop = false
    seen = []
    reader = Thread.new { seen << engine.session_state_snapshot[:thinking] until stop }
    300.times do |i|
      i.even? ? engine.switch_model!("main:gemma-x", typed: "deep") : engine.switch_model!("box:qwen-small", typed: "fast")
    end
    stop = true
    reader.join

    expect(seen).not_to be_empty
    expect(seen.uniq - legit).to eq([])
  end

  describe "a served ref (oai:served)" do
    def listed(id)
      allow(registry).to receive(:probe_models)
        .and_return([Samagotchi::LLM::ModelInfo.new(id: id, context_window: nil, supports_tools: nil, raw: {})])
      registry.refresh_served!("oai:served")
    end

    it "reads every setting by the id its host serves, with the price and the turn ref" do
      listed("gpt-x")
      model = described_class.of(registry, choice("oai:served"))

      expect(model.bare).to eq("gpt-x")
      expect(model.names).to eq(%w[gpt-x])
      expect(model.sampling_summary).to include("temperature=0.3")
      expect(model.price).to eq(registry.find_entry("oai").models["gpt-x"].price)
      expect(model.served_ref?).to be(true)
      expect(model.ref).to eq("oai:served")
      expect(model.turn_ref).to eq("oai:gpt-x")
    end

    it "takes a pinned id over the lookup" do
      listed("gpt-x")

      expect(described_class.of(registry, choice("oai:served"), served_id: "shared-m").bare).to eq("shared-m")
    end

    it "is the word on the host's client while nothing is known, with no raise and no request" do
      allow(registry).to receive(:probe_models).and_raise("no request")
      model = described_class.of(registry, choice("oai:served"))

      expect(model.bare).to eq("served")
      expect(model.client).to be(registry.find_entry("oai").client)
      expect(model.turn_ref).to eq("oai:served")
      expect(model.sampling).to eq(Samagotchi::SamplingSettings::EMPTY)
    end

    it "keeps turn_ref the stored ref for every other model" do
      expect(described_class.of(registry, choice("oai:gpt-x")).turn_ref).to eq("oai:gpt-x")
    end
  end
end
