# frozen_string_literal: true

require "spec_helper"
require "samagotchi/engine"
require "samagotchi/cache_confirm"
require "samagotchi/session"

# Engine#cache_restart_tokens / #cache_restart_cached / #cache_restart_price and the
# parenthesis's price part, with a turn fed straight into the engine's metrics:
# a turn with two generations (100k then 176k of cached reads) says the LAST
# generation's count, never the turn's sum.
RSpec.describe "Engine cache-restart facts" do
  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  def engine
    @engine ||= Samagotchi::Engine.new(client: instance_double(Samagotchi::Client), plugins: false)
  end

  def feed(events) = events.each { |e| engine.metrics.call(e) }

  def two_generations(cached_1: 100_000, cached_2: 176_000, prompt_1: 100_000, prompt_2: 182_000)
    feed([
      { type: :turn_started, session_id: "s", prompt: "hi" },
      { type: :generation_started, iteration: 1 },
      { type: :generation_chunk, iteration: 1, content: "a",
        payload: { "usage" => { "prompt_tokens" => prompt_1, "completion_tokens" => 5,
                                "prompt_tokens_details" => { "cached_tokens" => cached_1 } } } },
      { type: :generation_completed, iteration: 1 },
      { type: :generation_started, iteration: 2 },
      { type: :generation_chunk, iteration: 2, content: "b",
        payload: { "usage" => { "prompt_tokens" => prompt_2, "completion_tokens" => 5,
                                "prompt_tokens_details" => { "cached_tokens" => cached_2 } } } },
      { type: :generation_completed, iteration: 2 },
      { type: :turn_completed }
    ])
  end

  it "says the last generation's cached reads, never the turn's sum" do
    two_generations
    e = engine

    expect(e.metrics.snapshot[:turn_records].last[:cached_tokens_sum]).to eq(276_000)
    expect(e.cache_restart_tokens).to eq(182_005)
    expect(e.cache_restart_cached).to eq(176_000)
    expect(Samagotchi::CacheConfirm.cost_notes(:full, e, reader: "the model", price: nil).first)
      .to include("(about 182k tokens, 176k of them cached now)")
  end

  it "leaves out the cached part when the count exceeds the size" do
    two_generations(cached_2: 400_000)
    e = engine

    expect(e.cache_restart_cached).to be_nil
    expect(Samagotchi::CacheConfirm.cost_notes(:full, e, reader: "the model", price: nil).first)
      .to include("(about 182k tokens)")
    expect(Samagotchi::CacheConfirm.cost_notes(:full, e, reader: "the model", price: nil).first)
      .not_to include("cached")
  end

  it "says nothing about the cache without a reply's context count" do
    e = engine

    expect(e.cache_restart_tokens).to be_nil
    expect(e.cache_restart_cached).to be_nil
  end
end
