# frozen_string_literal: true

require "spec_helper"
require "samagotchi/failure_line"
require "samagotchi/llm/errors"

RSpec.describe Samagotchi::LLM::VisionUnsupported do
  def provider_error(status: 500, message: "image input is not supported")
    Samagotchi::LLM::ProviderErrors.from_response(
      status: status, body: JSON.generate(error: { message: message }), host: "box"
    )
  end

  it "marks a provider refusal and adds the earlier-images hint only to it" do
    provider = provider_error
    own = described_class.new("box: the server has no vision model loaded", host: "box")

    expect(provider).to be_a(described_class)
    expect(provider).to be_provider_refused
    expect(own).not_to be_provider_refused
    expect(provider.summary).to end_with("; earlier images go as text lines from your next message")
    expect(own.summary).not_to include("earlier images go as text lines")
    expect(Samagotchi::FailureLine.for(provider)).to eq(provider.summary)
    expect(Samagotchi::FailureLine.for(own)).to eq(own.summary)
  end

  it "marks an error read from a mid-stream error object" do
    raw = JSON.generate(error: { code: 500, message: "image input is not supported" })
    error = Samagotchi::LLM::ProviderErrors.from_error_json(raw, host: "box")

    expect(error).to be_a(described_class)
    expect(error).to be_provider_refused
  end

  it "does not mark other provider failures as image refusals" do
    expect(provider_error(message: "bad request")).not_to be_a(described_class)
    expect(provider_error(status: 500, message: "boom")).not_to be_a(described_class)
  end
end
