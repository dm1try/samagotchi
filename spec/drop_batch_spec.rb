# frozen_string_literal: true

require "spec_helper"
require "samagotchi/llm_context_edit"
require "samagotchi/working_set_steer"

RSpec.describe Samagotchi::WorkingSetSteer do
  let(:now) { "2026-12-14T12:00:00.000Z" }

  def cart_conversation
    body = (1..40).map { |n| "#{n}: line #{n} of the cart" }.join("\n")
    [{ role: "system", content: "You are chi." },
     { role: "model", content: "", tool_calls: [{ id: "c1", name: "read", arguments: { "path" => "lib/cart.rb" } }] },
     { role: "tool_response", content: "[read]\n#{body}", tool_call_id: "c1", tool_ids: ["t1"] }]
  end

  it "a drop saves a batched applied edit" do
    root = "/work/shop"
    conversation = cart_conversation

    done = described_class.drop(conversation, described_class.target("lib/cart.rb", cwd: root),
                                strategy: :none, cwd: root, now: now)

    edit = Samagotchi::LLMContextEdit.on(conversation[2])["t1"]
    expect(edit).to have_attributes(kind: :drop)
    expect(edit.batch).to match(/\Ab[0-9a-f]{4}\z/)

    expect(done.batch_id).to eq(edit.batch)
  end

  it "an undrop takes the drop back through the batch" do
    root = "/work/shop"
    conversation = cart_conversation

    described_class.drop(conversation, described_class.target("lib/cart.rb", cwd: root),
                         strategy: :none, cwd: root, now: now)

    done = described_class.undrop(conversation, described_class.target("lib/cart.rb", cwd: root),
                                  strategy: :none, cwd: root)

    expect(Samagotchi::LLMContextEdit.on(conversation[2])["t1"]).to be_nil

    expect(done.batch_id).to match(/\Ab[0-9a-f]{4}\z/)
  end
end
