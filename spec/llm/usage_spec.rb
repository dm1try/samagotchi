# frozen_string_literal: true

require "spec_helper"
require "samagotchi/llm/usage"

RSpec.describe Samagotchi::LLM::Usage do
  it "reads server counts from a payload, through TokenUsage" do
    usage = described_class.from_payload({ "usage" => { "prompt_tokens" => 314, "completion_tokens" => 75 } })

    expect(usage).to eq(described_class.new(prompt_tokens: 314, completion_tokens: 75, source: :server))
    expect(usage.total_tokens).to eq(389)
  end

  it "keeps draft counts and a reported zero, but not absent fields" do
    usage = described_class.from_payload(
      "usage" => { "prompt_tokens" => 10, "completion_tokens" => 4 },
      "timings" => { "draft_n" => 3, "draft_n_accepted" => 2 }
    )
    expect(usage).to have_attributes(out: 4, draft_n: 3, draft_accepted: 2)

    zero = described_class.from_payload(
      "usage" => { "prompt_tokens" => 10, "completion_tokens" => 0 },
      "timings" => { "draft_n" => 0, "draft_n_accepted" => 0 }
    )
    expect(zero).to have_attributes(out: 0, draft_n: 0, draft_accepted: 0)

    absent = described_class.from_payload("usage" => { "prompt_tokens" => 10 })
    expect(absent).to have_attributes(out: nil, draft_n: nil, draft_accepted: nil)
    expect(absent.draft_fields).to be_empty
    expect(described_class.none.out).to be_nil
  end

  it "keeps the prompt-cache counts, as the event and log fields" do
    usage = described_class.from_payload({ "usage" => { "prompt_tokens" => 15_000, "completion_tokens" => 5,
                                                        "prompt_tokens_details" => { "cached_tokens" => 14_728,
                                                                                     "cache_write_tokens" => 200 } } })

    expect(usage).to have_attributes(cached_tokens: 14_728, cache_write_tokens: 200)
    expect(usage.cache_fields).to eq(prompt_tokens: 15_000, cached_tokens: 14_728, cache_write_tokens: 200)
  end

  it "reports no cache write it wasn't told of, and no cache fields without server counts" do
    usage = described_class.new(prompt_tokens: 100, completion_tokens: 2, source: :server)

    expect(usage.cache_fields).to eq(prompt_tokens: 100, cached_tokens: 0, cache_write_tokens: nil)
    expect(described_class.none.cache_fields).to eq({})
  end

  it "keeps OpenRouter's reported cost and the reasoning tokens" do
    usage = described_class.from_payload({ "usage" => { "prompt_tokens" => 900, "completion_tokens" => 40, "cost" => 0.0012,
                                                        "completion_tokens_details" => { "reasoning_tokens" => 25 } } })

    expect(usage).to have_attributes(cost: 0.0012, reasoning_tokens: 25)
  end

  it "keeps a reported cost of 0 as 0 (a free model), not nil" do
    usage = described_class.from_payload({ "usage" => { "prompt_tokens" => 9, "completion_tokens" => 4, "cost" => 0 } })

    expect(usage.cost).to eq(0)
    expect(usage.cost).not_to be_nil
  end

  it "has no cost and no reasoning tokens when the payload reports none" do
    usage = described_class.from_payload({ "usage" => { "prompt_tokens" => 9, "completion_tokens" => 4 } })

    expect(usage).to have_attributes(cost: nil, reasoning_tokens: 0)
    expect(described_class.none).to have_attributes(cost: nil, reasoning_tokens: 0)
  end

  it "is nil for a payload without counts" do
    expect(described_class.from_payload({ "content" => "hi" })).to be_nil
  end

  it "has a zero value that says there was nothing to count" do
    expect(described_class.none).to eq(described_class.new(prompt_tokens: 0, completion_tokens: 0, source: :none))
  end
end
