# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/llm_context_edit"
require "samagotchi/llm_context_forget"
require "samagotchi/llm_context_strategy"
require "samagotchi/llm_context_apply"
require "samagotchi/tools/builtin_calls"

RSpec.describe Samagotchi::LLMContextForget do
  let(:now) { "2026-12-14T12:00:00.000Z" }

  # One step of a chat session: the model's call and its result, with id t<n>.
  def step(n, name, args, output)
    [{ role: "model", content: "", tool_calls: [{ id: "c#{n}", name: name, arguments: args }] },
     { role: "tool_response", content: "[#{name}]\n#{output}", tool_call_id: "c#{n}", tool_ids: ["t#{n}"] }]
  end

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

  it "a forget saves a batched staged edit and writes one record" do
    conversation = [
      { role: "system", content: "base" },
      { role: "user", content: "fix it" },
      *step(1, "read", { "path" => "a.rb" }, (1..16).map { |n| "line #{n}" }.join("\n")),
      { role: "model", content: "", tool_calls: [{ id: "c6", name: "forget_outputs", arguments: {} }] }
    ]
    resolved = Samagotchi::LLMContextStrategy::Resolved.new(layers: %i[stale forget], strategy: %i[stale forget],
                                                            source: :config, apply: :next_request, protect_steps: 0)
    tr = Samagotchi::LLMContextForget::Turn.new(conversation: conversation, context: nil)
    call = Samagotchi::Tools::BuiltinCalls.build("forget_outputs", { "ids" => ["t1"], "note" => "a.rb is read" })
    apply = lambda do
      Samagotchi::LLMContextApply.run!(conversation, layers: resolved.active_layers, rule: resolved.apply,
                                      moment: :request, protect_steps: resolved.protect_steps, root: dir, now: now)
    end

    Samagotchi::LLMContextForget.call(tr, call, llm_context: resolved, apply: apply, root: dir, now: now)

    edit = Samagotchi::LLMContextEdit.on(conversation[3])["t1"]
    expect(edit).to have_attributes(kind: :forget)
    expect(edit.batch).to match(/\Ab[0-9a-f]{4}\z/)

    record = records.find { |r| r.event == "llm_context_edit" }
    expect(record.tag).to eq("model")
    expect(record.fields).to include("kind" => "forget", "ids" => "t1", "by" => "model", "batch" => edit.batch)
  end
end
