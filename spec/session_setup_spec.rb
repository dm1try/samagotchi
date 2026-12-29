# frozen_string_literal: true

require "spec_helper"
require "samagotchi/session_setup"
require "samagotchi/session"

RSpec.describe Samagotchi::SessionSetup do
  it "is empty with no setting of its own" do
    expect(described_class.new).to be_empty
    expect(described_class.new(llm_context: Samagotchi::LLMContextOverride.new(apply: :turn_end))).not_to be_empty
    expect(described_class.new(thinking: :low)).not_to be_empty
    expect(described_class.new(reasoning_history: :drop)).not_to be_empty
    expect(described_class.new(appended_prompt_files: ["/r/a.md"])).not_to be_empty
    expect(described_class.new(toolkit: Samagotchi::Toolkit.new(name: "lean"))).not_to be_empty
    expect(described_class.new(toolkit: Samagotchi::Toolkit.new(name: "lean")).toolkit_origin).to eq("chosen")
    expect(described_class.new(toolkit_origin: "chosen")).not_to be_empty
    expect(described_class.new(settings: Samagotchi::SessionConfig::Settings.new(bundles: { "cost-cap" => { "cap" => 3 } }))).not_to be_empty
    expect(described_class.new(settings: Samagotchi::SessionConfig::Settings.new(bundles: {}))).to be_empty
    expect(described_class.new(parent_answers: "hard")).not_to be_empty
    expect(described_class.new(working_set_pins: [{ "kind" => "file", "key" => "/r/a.rb" }])).not_to be_empty
    expect(described_class.new(preloaded_memory_names: ["notes"])).not_to be_empty
    expect(described_class.new(muted_memory_names: ["noisy"])).not_to be_empty
  end

  it "normalizes and freezes preloaded and muted memory names" do
    setup = described_class.new(preloaded_memory_names: [" a ", "", :b, "a"],
                                muted_memory_names: [" noisy ", nil, "noisy"])

    expect(setup.preloaded_memory_names).to eq(%w[a b])
    expect(setup.preloaded_memory_names).to be_frozen
    expect(setup.muted_memory_names).to eq(["noisy"])
    expect(setup.muted_memory_names).to be_frozen
  end

  it "keeps bundle settings frozen, string-keyed" do
    setup = described_class.new(settings: Samagotchi::SessionConfig::Settings.new(bundles: { "cost-cap": { cap: 3 } }))
    expect(setup.settings.bundles).to eq("cost-cap" => { "cap" => 3 })
    expect(setup.settings.bundles).to be_frozen
    expect(described_class.new.settings.bundles).to eq({})
  end

  it "takes a session's own settings, and none from no session" do
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd)
    # A session without a toolkit (from before them) is on full: its
    # continue and fork too, never config's default.
    expect(described_class.of(session)).to eq(described_class.new(toolkit: Samagotchi::Toolkit.new(name: "full"),
                                                                  toolkit_origin: "inherited", bundles_out: []))
    # One started on full when that was the default stays on it.
    session.toolkit = Samagotchi::Toolkit.new(name: "full")
    session.toolkit_origin = "default"
    [false, true].each do |forked|
      expect(described_class.of(session, forked: forked))
        .to have_attributes(toolkit: Samagotchi::Toolkit.new(name: "full"), toolkit_origin: "inherited")
    end
    session.toolkit = Samagotchi::Toolkit.new(name: "lean", remove: ["web_fetch"])
    expect(described_class.of(session).toolkit).to eq(session.toolkit)
    expect(described_class.of(session).toolkit_origin).to eq("inherited")

    session.llm_context = Samagotchi::LLMContextOverride.new(strategy: [:stale])
    expect(described_class.of(session).llm_context).to eq(Samagotchi::LLMContextOverride.new(strategy: [:stale]))
    session.thinking = :off
    expect(described_class.of(session).thinking).to eq(:off)
    session.reasoning_history = :all
    expect(described_class.of(session).reasoning_history).to eq(:all)
    session.appended_prompt_files = ["/r/a.md"]
    expect(described_class.of(session).appended_prompt_files).to eq(["/r/a.md"])
    session.settings = Samagotchi::SessionConfig::Settings.new(core: { "recap.enabled" => false }, bundles: { "cost-cap" => { "cap" => 2 } })
    expect(described_class.of(session).settings.bundles).to eq("cost-cap" => { "cap" => 2 })
    expect(described_class.of(session).settings.core).to eq("recap.enabled" => false)
    session.parent_answers = "standard"
    expect(described_class.of(session).parent_answers).to eq("standard")
    session.preloaded_memory_names = %w[project/a system/b]
    session.muted_memory_names = %w[project/noisy system/noisy]
    expect(described_class.of(session).preloaded_memory_names).to eq(%w[project/a system/b])
    expect(described_class.of(session).muted_memory_names).to eq(%w[project/noisy system/noisy])
    session.working_set_pins = [{ "kind" => "file", "key" => "/r/a.rb" }]
    expect(described_class.of(session).working_set_pins).to eq([Samagotchi::WorkingSetPin.new(kind: "file", key: "/r/a.rb")])
    expect(described_class.of(nil)).to be_empty
  end

  it "carries the delegate memory only when the new session is a delegate" do
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd,
                                              parent_id: "parent", delegate: true,
                                              setup: described_class.new(preloaded_memory_names: %w[user/a system/delegated]))

    expect(described_class.of(session).preloaded_memory_names).to eq(["user/a"])
    ordinary = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd,
                                               setup: described_class.new(preloaded_memory_names: ["system/delegated"]))
    expect(described_class.of(ordinary).preloaded_memory_names).to eq(["system/delegated"])
    expect(described_class.of(ordinary, forked: true).preloaded_memory_names).to be_empty
  end

  it "starts a new session with its settings" do
    override = Samagotchi::LLMContextOverride.new(budget_tokens: 0)
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd,
                                              setup: described_class.new(llm_context: override, thinking: :medium,
                                                                         reasoning_history: :drop,
                                                                         appended_prompt_files: ["/r/a.md"],
                                                                         preloaded_memory_names: ["notes"],
                                                                         muted_memory_names: ["noisy"],
                                                                         settings: Samagotchi::SessionConfig::Settings.new(bundles: { "x" => { "k" => 1 } }),
                                                                         parent_answers: "hard",
                                                                         working_set_pins: [{ kind: "memory", key: "notes" }]))

    expect(session).to have_attributes(llm_context: override, thinking: :medium, reasoning_history: :drop,
                                       appended_prompt_files: ["/r/a.md"], settings: Samagotchi::SessionConfig::Settings.new(bundles: { "x" => { "k" => 1 } }),
                                       preloaded_memory_names: ["notes"], muted_memory_names: ["noisy"],
                                       parent_answers: "hard",
                                       working_set_pins: [Samagotchi::WorkingSetPin.new(kind: "memory", key: "notes")])
  end

  it "reads pins from a file's form, leaving out repeats and entries without a kind or key" do
    pins = Samagotchi::WorkingSetPin.list([{ "kind" => "file", "key" => "/r/a.rb" }, { kind: "file", key: "/r/a.rb" },
                                           { "kind" => "url" }, "junk", Samagotchi::WorkingSetPin.new(kind: "url", key: "https://x")])
    expect(pins.map(&:to_file)).to eq([{ "kind" => "file", "key" => "/r/a.rb" }, { "kind" => "url", "key" => "https://x" }])
    expect(pins).to be_frozen
  end
end
