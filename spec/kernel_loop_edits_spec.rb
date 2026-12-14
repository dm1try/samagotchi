# frozen_string_literal: true

require "spec_helper"
require "samagotchi/kernel_loop"
require_relative "support/test_kernel"

RSpec.describe Samagotchi::KernelLoop do
  let(:client) { test_client }
  let(:kernel) { test_kernel(client: client) }

  # A model's entry with edits saved on it rides along with the rest of a
  # native turn's sanitize_history — both branches — so a newer edit format
  # (whole-entry edits) survives a resumed run. The prompt formatter never
  # reads the edits, so nothing sent changes.
  let(:edits) do
    { "t1" => { "kind" => "forget", "note" => "a.rb: nothing", "by" => "model",
                "staged_at" => "2026-12-14T12:00:00.000Z", "applied_at" => nil, "batch" => "b7k2" } }
  end

  it "keeps edits on a model's entry through prepare_conversation, with or without kept thoughts" do
    messages = [{ role: "user", content: "draw" },
                { role: "model", content: "answer", edits: edits }]

    [nil, 0].each do |keep|
      prepared = kernel.send(:prepare_conversation, messages, keep_thought_from: keep)
      expect(prepared.last[:edits]).to eq(edits)
    end
  end

  it "keeps edits on a model's entry through a native turn" do
    edited = { role: "model", content: "answer", edits: edits }
    allow(client).to receive(:complete).and_return("hello")

    result = kernel.run([edited, { role: "user", content: "again" }])

    model = result.conversation.find { |m| m[:content] == "answer" }
    expect(model).to include(:role => "model", :edits => edits)
  end
end
