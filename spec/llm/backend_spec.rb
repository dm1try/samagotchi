# frozen_string_literal: true

require "samagotchi/llm/backend"

RSpec.describe Samagotchi::LLM::ModelBackend do
  it "raises NotImplementedError for #complete" do
    expect { described_class.new.complete(messages: []) }.to raise_error(NotImplementedError)
  end

  it "loads no tools and takes no tool changes unless its wire does, so the native loop doesn't" do
    native = Samagotchi::LLM::NativeBackend.new(kernel: nil)

    expect([native.loads_tools?("m"), native.tool_changes?("m")]).to eq([false, false])
  end
end
