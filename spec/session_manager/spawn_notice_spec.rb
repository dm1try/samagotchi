# frozen_string_literal: true

require "tmpdir"
require "json"
require "spec_helper"
require "samagotchi/session_manager"
require "samagotchi/bridge/card_store"
require "samagotchi/model_switch_effects"
require_relative "../support/session_manager_context"

RSpec.describe Samagotchi::SessionManager, "spawn-time canonical notices" do
  include_context "session manager files"

  before do
    allow(Process).to receive(:spawn).and_return(12_345)
    allow(Samagotchi::ModelProfile).to receive(:model_warning).and_return(nil)
    stub_hosts_config("main" => { "host" => "localhost", "port" => 8080 })
  end

  def spawn(**options)
    spawn_session_for_spec(described_class, prompt: nil, model_name: "main:x", state_dir: tmpdir, **options)
  end

  def effects(*lines)
    changes = lines.map { |line| Samagotchi::ModelSwitchEffects::Change.new(line: line) }
    Samagotchi::ModelSwitchEffects::EffectSet.new(lines, changes)
  end

  def use_effects(*lines)
    allow(Samagotchi::ModelSwitchEffects).to receive(:for_session).and_return(effects(*lines))
  end

  def cards_path(id) = File.join(Samagotchi::Session.session_dir(id, state_dir: tmpdir), "cards.json")

  def write_cards(id, body)
    FileUtils.mkdir_p(File.dirname(cards_path(id)))
    File.write(cards_path(id), body)
  end

  def partial_cards(text)
    JSON.generate(version: 2, turn_log: [], entries: [
      { type: "hook_notice", hook: "model", text: text, level: "info", in_turn: false }
    ])
  end

  it "keeps confirmed notices out of model_warning and does not save the transient readers" do
    use_effects("thinking changed", "budget changed")
    session = spawn(setup: Samagotchi::SessionSetup.new(thinking: :low))

    expect(session.notice_lines).to eq(["thinking changed", "budget changed"])
    expect(session.notice_fallback_lines).to eq([])
    expect(session.model_warning).to be_nil
    expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).notice_lines).to be_nil
    texts = Samagotchi::Bridge::CardStore.saved(Samagotchi::Session.session_dir(session.id, state_dir: tmpdir)).map { |entry| entry[:text] }
    expect(texts).to include("thinking changed", "budget changed")
  end

  def saved_notices(id)
    Samagotchi::Bridge::CardStore.saved(Samagotchi::Session.session_dir(id, state_dir: tmpdir)).map { |entry| entry.values_at(:level, :text) }
  end

  def make_session(model_name)
    Samagotchi::Session.new_session(mode: "assist", model_name: model_name, working_directory: tmpdir)
                       .tap { |made| made.save(state_dir: tmpdir) }
  end

  describe "a named model its host doesn't list" do
    before { allow(Samagotchi::ModelProfile).to receive(:model_warning).and_return("main doesn't list x") }

    it "saves it as a warning, before the setting lines" do
      use_effects("budget changed")
      session = spawn(setup: Samagotchi::SessionSetup.new(thinking: :low))

      expect(saved_notices(session.id)).to eq([["warn", "main doesn't list x"], ["info", "budget changed"]])
      expect(session.notice_lines).to eq(["main doesn't list x", "budget changed"])
      expect(session.model_warning).to be_nil
    end

    it "leaves it in model_warning, first, when the conversation can't be written" do
      use_effects("budget changed")
      id = SecureRandom.uuid
      write_cards(id, "{not json")
      session = spawn(session_id: id, setup: Samagotchi::SessionSetup.new(thinking: :low))

      expect(session.notice_lines).to eq([])
      expect(session.model_warning).to eq("main doesn't list x; budget changed")
    end

    it "saves it for a child whose model isn't its parent's" do
      child = spawn(parent_id: make_session("main:other").id, model_name: "main:x")

      expect(child.notice_lines).to eq(["main doesn't list x"])
    end

    it "checks nothing for the default model, a child on its parent's model or a link on the same one" do
      allow(Samagotchi::ModelProfile).to receive(:default_model_name).and_return("main:x")
      source = make_session("main:x")
      sessions = [spawn(model_name: nil), spawn(model_name: " "), spawn(parent_id: source.id), spawn(continues: source.id)]

      expect(sessions.map(&:notice_lines)).to all(eq([]))
      expect(sessions.map(&:model_warning)).to all(be_nil)
      expect(Samagotchi::ModelProfile).not_to have_received(:model_warning)
    end
  end

  it "does not compute or probe effects for an omitted model or without session-owned values" do
    allow(Samagotchi::ModelProfile).to receive(:default_model_name).and_return("main:x")
    allow(Samagotchi::ModelSwitchEffects).to receive(:for_session)

    omitted = spawn(model_name: nil, setup: Samagotchi::SessionSetup.new(thinking: :low))
    plain = spawn(setup: Samagotchi::SessionSetup.new)

    expect(Samagotchi::ModelSwitchEffects).not_to have_received(:for_session)
    expect(omitted.thinking).to eq(:low)
    expect(omitted.notice_lines).to eq([])
    expect(plain.notice_lines).to eq([])
  end

  it "fits a scratch session's and a child's settings to a model of its own, not to its parent's" do
    use_effects("budget changed")
    setup = Samagotchi::SessionSetup.new(thinking: :low)
    parent = make_session("main:other")

    expect(spawn(scratch: true, setup: setup).notice_lines).to eq(["budget changed"])
    expect(spawn(parent_id: parent.id, setup: setup).notice_lines).to eq(["budget changed"])
    expect(Samagotchi::ModelSwitchEffects).to have_received(:for_session).twice
    expect(spawn(parent_id: parent.id, model_name: "main:other", setup: setup)).to have_attributes(notice_lines: [], thinking: :low)
    expect(Samagotchi::ModelSwitchEffects).to have_received(:for_session).twice
  end

  describe "with notices given (a setup its caller fitted)" do
    let(:notices) { described_class::SpawnNotices }

    it "computes nothing, even with none to save, and still checks the model" do
      use_effects("computed again")
      allow(Samagotchi::ModelProfile).to receive(:model_warning).and_return("main doesn't list x")
      session = spawn(setup: Samagotchi::SessionSetup.new(thinking: :low), notices: notices.new)

      expect(session.notice_lines).to eq(["main doesn't list x"])
      expect(Samagotchi::ModelSwitchEffects).not_to have_received(:for_session)
    end

    it "saves the given warnings, the unlisted model, then the lines" do
      allow(Samagotchi::ModelProfile).to receive(:model_warning).and_return("main doesn't list x")
      session = spawn(notices: notices.new(warnings: ["fell back"], lines: ["budget changed"]))

      expect(saved_notices(session.id))
        .to eq([["warn", "fell back"], ["warn", "main doesn't list x"], ["info", "budget changed"]])
    end

    it "lets before_spawn save them ahead of its own steps, once" do
      seen = nil
      before = lambda do |session, &save|
        save.call
        seen = saved_notices(session.id)
      end
      session = spawn(notices: notices.new(lines: ["one"]), before_spawn: before)

      expect(seen).to eq([%w[info one]])
      expect(saved_notices(session.id)).to eq([%w[info one]])
    end
  end

  it "uses model_warning only for lines that could not be saved and still starts the worker" do
    use_effects("one", "two")
    allow(Samagotchi::AtomicFile).to receive(:write).and_wrap_original do |original, path, *args, **kwargs|
      raise IOError, "cards unavailable" if File.basename(path) == "cards.json"

      original.call(path, *args, **kwargs)
    end

    session = spawn(setup: Samagotchi::SessionSetup.new(thinking: :low))

    expect(session.notice_lines).to eq([])
    expect(session.notice_fallback_lines).to eq(%w[one two])
    expect(session.model_warning).to eq("one; two")
    expect(Process).to have_received(:spawn)
  end

  it "reads back a pre-existing partial file after a failed batch" do
    id = SecureRandom.uuid
    write_cards(id, partial_cards("old"))
    use_effects("old", "new")
    allow(Samagotchi::AtomicFile).to receive(:write).and_wrap_original do |original, path, *args, **kwargs|
      raise IOError, "cards unavailable" if File.basename(path) == "cards.json"

      original.call(path, *args, **kwargs)
    end

    session = spawn(session_id: id, setup: Samagotchi::SessionSetup.new(thinking: :low))

    expect(session.notice_lines).to eq(["old"])
    expect(session.notice_fallback_lines).to eq(["new"])
    expect(session.model_warning).to eq("new")
    expect(JSON.parse(File.read(cards_path(id)))["entries"].map { |entry| entry["text"] }).to eq(["old"])
  end

  it "leaves a newer cards file alone and falls back without stopping the worker" do
    id = SecureRandom.uuid
    original = JSON.generate(version: 99, turn_log: [], entries: [])
    write_cards(id, original)
    use_effects("notice")

    session = spawn(session_id: id, setup: Samagotchi::SessionSetup.new(thinking: :low))

    expect(session.notice_lines).to eq([])
    expect(session.notice_fallback_lines).to eq(["notice"])
    expect(session.model_warning).to eq("notice")
    expect(File.read(cards_path(id))).to eq(original)
    expect(Process).to have_received(:spawn)
  end

  it "treats an unreadable cards file as read-only for the batch" do
    id = SecureRandom.uuid
    write_cards(id, "{not json")
    use_effects("notice")

    session = spawn(session_id: id, setup: Samagotchi::SessionSetup.new(thinking: :low))

    expect(session.notice_fallback_lines).to eq(["notice"])
    expect(File.read(cards_path(id))).to eq("{not json")
  end

  it "reports capacity-evicted lines as fallbacks in canonical order" do
    lines = (1..21).map { |n| "notice #{n}" }
    session = spawn(notices: described_class::SpawnNotices.new(lines: lines))

    expect(session.notice_lines).to eq(lines.drop(1))
    expect(session.notice_fallback_lines).to eq(["notice 1"])
    expect(session.model_warning).to eq("notice 1")
  end

  it "retains an independent clearing notice beside an unrelated clear effect" do
    clearing = "session thinking low cleared: small sets high"
    change = Samagotchi::ModelSwitchEffects::Change.new(line: "unrelated clear", thinking: :clear, alias_level: :high)
    set = Samagotchi::ModelSwitchEffects::EffectSet.new(["unrelated clear"], [change])

    expect(described_class.canonical_notice_lines(effects: set, clearing: clearing)).to eq(["unrelated clear", clearing])
  end

  it "prefers a matching clearing effect with or without its override explanation" do
    clearing = "session thinking low cleared: small sets high"
    explained = "#{clearing}; SAMAGOTCHI_THINKING_LEVEL overrides the alias"
    [clearing, explained].each do |line|
      change = Samagotchi::ModelSwitchEffects::Change.new(line: line, thinking: :clear, alias_level: :high)
      set = Samagotchi::ModelSwitchEffects::EffectSet.new([line], [change])

      expect(described_class.canonical_notice_lines(effects: set, clearing: clearing)).to eq([line])
    end
  end

  it "keeps retarget, effect, and independent clearing lines in canonical order" do
    retarget = "small now means main:new-model, was main:old-model"
    clearing = "session thinking low cleared: small sets high"
    budget = Samagotchi::ModelSwitchEffects::Change.new(line: "budget changed", budget_tokens: 128_000)
    set = Samagotchi::ModelSwitchEffects::EffectSet.new([budget.line], [budget])

    expect(described_class.canonical_notice_lines(retarget: retarget, effects: set, clearing: clearing))
      .to eq([retarget, "budget changed", clearing])
  end

  it "removes exact duplicate notices without reordering them" do
    set = Samagotchi::ModelSwitchEffects::EffectSet.new(%w[effect effect], [])

    expect(described_class.canonical_notice_lines(retarget: "retarget", effects: set))
      .to eq(%w[retarget effect])
  end

  it "passes the originally typed alias to the warning check and stores one alias pass" do
    warning_args = []
    allow(Samagotchi::ModelProfile).to receive(:model_warning) do |name, **|
      warning_args << name
      nil
    end
    allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return("a" => "b", "b" => "main:x")

    session = spawn(model_name: "a")

    expect(warning_args).to eq(["a"])
    expect(session).to have_attributes(model_name: "b", model_typed: "a")
  end

  it "keeps simple alias retargeting on the same one-pass target" do
    warning_args = []
    allow(Samagotchi::ModelProfile).to receive(:model_warning) do |name, **|
      warning_args << name
      nil
    end
    allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return("small" => "main:new-model")

    session = spawn(model_name: "small")

    expect(warning_args).to eq(["small"])
    expect(session).to have_attributes(model_name: "main:new-model", model_typed: "small")
  end
end
