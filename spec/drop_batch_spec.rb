# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/llm_context_edit"
require "samagotchi/working_set_steer"

RSpec.describe Samagotchi::WorkingSetSteer do
  let(:now) { "2026-12-14T12:00:00.000Z" }

  let(:dir) { Dir.mktmpdir("samagotchi-log") }
  let(:path) { File.join(dir, "chi.log") }

  before do
    Samagotchi::Log.configure(path: path, stderr: false)
  end

  after do
    Samagotchi::Log.reset!
    FileUtils.remove_entry(dir)
  end

  def records
    File.open(path) { |io| Samagotchi::LogLine.each_record(io).to_a }
  end

  def cart_conversation
    body = (1..40).map { |n| "#{n}: line #{n} of the cart" }.join("\n")
    [{ role: "system", content: "You are chi." },
     { role: "model", content: "", tool_calls: [{ id: "c1", name: "read", arguments: { "path" => "lib/cart.rb" } }] },
     { role: "tool_response", content: "[read]\n#{body}", tool_call_id: "c1", tool_ids: ["t1"] }]
  end

  it "a drop saves a batched applied edit and writes one record" do
    root = "/work/shop"
    conversation = cart_conversation

    Samagotchi::WorkingSetSteer.drop(conversation, Samagotchi::WorkingSetSteer.target("lib/cart.rb", cwd: root),
                                      strategy: :none, cwd: root, now: now)

    edit = Samagotchi::LLMContextEdit.on(conversation[2])["t1"]
    expect(edit).to have_attributes(kind: :drop)
    expect(edit.batch).to match(/\Ab[0-9a-f]{4}\z/)

    record = records.find { |r| r.event == "llm_context_edit" }
    expect(record.tag).to eq("model")
    expect(record.fields).to include("kind" => "drop", "ids" => "t1", "by" => "user", "batch" => edit.batch)
  end

  it "an undrop takes the drop back through the batch and writes one record" do
    root = "/work/shop"
    conversation = cart_conversation

    Samagotchi::WorkingSetSteer.drop(conversation, Samagotchi::WorkingSetSteer.target("lib/cart.rb", cwd: root),
                                      strategy: :none, cwd: root, now: now)

    Samagotchi::WorkingSetSteer.undrop(conversation, Samagotchi::WorkingSetSteer.target("lib/cart.rb", cwd: root),
                                       strategy: :none, cwd: root)

    expect(Samagotchi::LLMContextEdit.on(conversation[2])["t1"]).to be_nil

    record = records.find { |r| r.event == "llm_context_edit" && r.fields["kind"] == "undrop" }
    expect(record.tag).to eq("model")
    expect(record.fields).to include("kind" => "undrop", "ids" => "t1", "by" => "user")
    expect(record.fields["batch"]).to match(/\Ab[0-9a-f]{4}\z/)
  end
end
