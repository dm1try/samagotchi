# frozen_string_literal: true

require "tmpdir"
require "spec_helper"
require "samagotchi/served_lookup"
require "samagotchi/host_registry"
require "samagotchi/llm/model_listing"

# What a host serves now, for the model value `served`: its own listing's
# one id, never its declared ids; cached reads make no request.
RSpec.describe Samagotchi::ServedLookup do
  let(:state_home) { Dir.mktmpdir("served-lookup") }
  let(:entry) { Samagotchi::HostRegistry::HostEntry.new(name: "main", host: "127.0.0.1", port: 8000, models: {}) }
  let(:clock_at) { [100.0] }
  let(:now_at) { [1_800_000_000] }
  let(:listed) { [%w[inkling-q4]] }
  let(:calls) { [] }
  let(:lister) do
    lambda do |listed_entry|
      calls << listed_entry.name
      value = listed.first
      raise value if value.is_a?(Exception)

      value.map { |id| Samagotchi::LLM::ModelInfo.new(id: id, context_window: nil, supports_tools: nil, raw: {}) }
    end
  end
  let(:adapter) { nil }
  let(:lookup) do
    described_class.new(lister: lister, adapter: ->(_entry) { adapter }, clock: -> { clock_at.first },
                        now: -> { now_at.first })
  end

  around { |example| with_env("XDG_STATE_HOME" => state_home) { example.run } }

  after { FileUtils.rm_rf(state_home) }

  it "resolves the one id the host lists, and caches it for reads with no request" do
    expect(lookup.refresh!(entry).id).to eq("inkling-q4")
    expect(lookup.cached(entry)).to eq("inkling-q4")
    expect(calls).to eq(%w[main])
  end

  it "remembers a failed listing for 30 s for callers taking an older one, never for a turn's start" do
    allow(Samagotchi::Log).to receive(:warn)
    listed[0] = RuntimeError.new("down")
    expect(lookup.refresh!(entry, max_age: 30).error).to be_a(RuntimeError)
    expect(lookup.refresh!(entry, max_age: 30).error.message).to eq("down")
    expect(calls).to eq(%w[main])

    expect(lookup.refresh!(entry, max_age: 0).error).to be_a(RuntimeError)
    expect(calls).to eq(%w[main main])

    clock_at[0] += 31
    listed[0] = %w[inkling-q8]
    expect(lookup.refresh!(entry, max_age: 30).id).to eq("inkling-q8")
    expect(calls).to eq(%w[main main main])
  end

  it "refuses a host that lists none" do
    listed[0] = []
    resolution = lookup.refresh!(entry)

    expect(resolution.id).to be_nil
    expect(resolution.refusal).to eq("host main lists no model; served needs exactly one")
  end

  it "refuses a host that lists several, naming at most five" do
    listed[0] = %w[a b c d e f g]
    resolution = lookup.refresh!(entry)

    expect(resolution.refusal).to eq("host main lists 7 models (a, b, c, d, e, …); served needs exactly one: pick one with /model")
    expect(lookup.cached(entry)).to be_nil
  end

  it "never counts the host's declared ids (hosts.<name>.models)" do
    declared = entry.dup.tap { |e| e.models = { "inkling-q8" => :declared, "qwen-x" => :declared } }

    expect(lookup.refresh!(declared).id).to eq("inkling-q4")
  end

  it "keeps the last id when a listing fails, with the error" do
    lookup.refresh!(entry)
    listed[0] = RuntimeError.new("connection refused")
    resolution = lookup.refresh!(entry)

    expect(resolution.id).to eq("inkling-q4")
    expect(resolution.refusal).to be_nil
    expect(resolution.error.message).to eq("connection refused")
  end

  it "answers a failed listing with nothing known as the error alone" do
    listed[0] = RuntimeError.new("connection refused")
    resolution = lookup.refresh!(entry)

    expect(resolution.id).to be_nil
    expect(resolution.error).to be_a(RuntimeError)
  end

  it "answers a listing that succeeded even when saving it fails" do
    lookup.refresh!(entry)
    listed[0] = %w[inkling-q8]
    allow(Samagotchi::ModelListStore).to receive(:save).and_raise(Errno::EACCES)

    expect(lookup.refresh!(entry)).to have_attributes(id: "inkling-q8", error: nil)
    expect(lookup.cached(entry)).to eq("inkling-q8")
  end

  it "never lets a listing that started earlier overwrite one that started later" do
    nested = true
    racing = described_class.new(lister: lambda do |listed_entry|
      if nested
        nested = false
        clock_at[0] += 1
        listed[0] = %w[inkling-q8]
        racing.refresh!(listed_entry) # started later, answers first
        next [Samagotchi::LLM::ModelInfo.new(id: "inkling-q4", context_window: nil, supports_tools: nil, raw: {})]
      end
      lister.call(listed_entry)
    end, adapter: ->(_e) {}, clock: -> { clock_at.first }, now: -> { now_at.first })

    expect(racing.refresh!(entry).id).to eq("inkling-q8")
    expect(racing.cached(entry)).to eq("inkling-q8")
  end

  it "honours max_age with its clock" do
    lookup.refresh!(entry)
    clock_at[0] += 10
    listed[0] = %w[inkling-q8]

    expect(lookup.refresh!(entry, max_age: 30).id).to eq("inkling-q4")
    clock_at[0] += 25
    expect(lookup.refresh!(entry, max_age: 30).id).to eq("inkling-q8")
    expect(lookup.refresh!(entry, max_age: 0).id).to eq("inkling-q8")
    expect(calls.size).to eq(3)
  end

  describe "the saved list (ModelListStore)" do
    it "is what a fresh process's cached read gives when it has exactly one id" do
      Samagotchi::ModelListStore.save("main", %w[inkling-q4], at: now_at.first - 60)

      expect(lookup.cached(entry)).to eq("inkling-q4")
      expect(calls).to be_empty
    end

    it "gives nothing with several ids, or when stale" do
      Samagotchi::ModelListStore.save("main", %w[a b], at: now_at.first)
      expect(lookup.cached(entry)).to be_nil

      other = described_class.new(lister: lister, adapter: ->(_e) {}, clock: -> { clock_at.first }, now: -> { now_at.first })
      Samagotchi::ModelListStore.save("main", %w[a], at: now_at.first - Samagotchi::ModelListStore::TTL_SECONDS - 1)
      expect(other.cached(entry)).to be_nil
    end

    it "is re-read only after its few seconds, a miss too" do
      expect(lookup.cached(entry)).to be_nil
      Samagotchi::ModelListStore.save("main", %w[inkling-q4], at: now_at.first)
      expect(lookup.cached(entry)).to be_nil
      clock_at[0] += described_class::SAVED_TTL
      expect(lookup.cached(entry)).to eq("inkling-q4")
    end

    it "is written by a listing when the ids changed or the saved entry is a day old" do
      Samagotchi::ModelListStore.save("main", %w[inkling-q4], at: now_at.first - 100)
      lookup.refresh!(entry)
      expect(Samagotchi::ModelListStore.find("main").at).to eq(now_at.first - 100)

      now_at[0] += described_class::SAVE_REFRESH
      lookup.refresh!(entry)
      expect(Samagotchi::ModelListStore.find("main").at).to eq(now_at.first)

      listed[0] = %w[inkling-q8]
      now_at[0] += 5
      lookup.refresh!(entry)
      expect(Samagotchi::ModelListStore.find("main")).to have_attributes(ids: %w[inkling-q8], at: now_at.first)
    end
  end

  describe "a chat host's adapter list" do
    let(:adapter) do
      Class.new do
        include Samagotchi::LLM::ModelListing

        def initialize = init_model_listing(60)
        def list_models = raise("no GET here")
      end.new
    end

    it "is read when fresh, and primed by a listing" do
      expect(lookup.cached(entry)).to be_nil
      lookup.refresh!(entry)
      expect(adapter.models_if_fresh.map(&:id)).to eq(%w[inkling-q4])

      fresh = described_class.new(lister: lister, adapter: ->(_e) { adapter }, clock: -> { clock_at.first })
      expect(fresh.cached(entry)).to eq("inkling-q4")
    end
  end

  it "forgets a host's listing on invalidate!" do
    lookup.refresh!(entry)
    lookup.invalidate!(entry)
    Samagotchi::ModelListStore.save("main", %w[a b], at: now_at.first)

    expect(lookup.cached(entry)).to be_nil
  end

  it "counts a listing's ids stripped, once each, no blanks: one is the id a served row runs on" do
    infos = [" q8 ", "q8", "", "q4"].map { |id| Samagotchi::LLM::ModelInfo.new(id: id, context_window: nil, supports_tools: nil, raw: {}) }

    expect(described_class.ids_of(infos)).to eq(%w[q8 q4])
    expect(described_class.one_id(infos.first(3))).to eq("q8")
    expect(described_class.one_id(infos)).to be_nil
    expect(described_class.one_id([])).to be_nil
  end
end
