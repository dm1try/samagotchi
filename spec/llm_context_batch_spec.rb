# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/llm_context_batch"
require "samagotchi/llm_context_edit"

RSpec.describe Samagotchi::LLMContextBatch do
  let(:now) { "2026-12-14T12:00:00.000Z" }
  let(:conversation) do
    [{ role: "system", content: "base" },
     *step(1, "read", { "path" => "a.rb" }, "a\nb\nc\nd\ne\nf\ng\nh\ni\nj"),
     *step(2, "execute", { "command" => "ls" }, "log line 1\nlog line 2")]
  end

  # One step of a chat session: the model's call and its result, with id t<n>.
  def step(n, name, args, output)
    [{ role: "model", content: "", tool_calls: [{ id: "c#{n}", name: name, arguments: args }] },
     { role: "tool_response", content: "[#{name}]\n#{output}", tool_call_id: "c#{n}", tool_ids: ["t#{n}"] }]
  end

  describe ".new_id" do
    it "is a 5-char id with a b and 4 hex chars, and unique" do
      id = described_class.new_id
      expect(id).to match(/\Ab[0-9a-f]{4}\z/)
      expect(described_class.new_id).not_to eq(id)
    end
  end

  describe ".call with a forget" do
    it "saves a staged edit with its keep lines, its offset and the batch id" do
      request = described_class::Request.new(
        ops: [described_class::Op.new(kind: :forget, refs: %w[t1 t2], keep: { "t1" => [[1, 2]] }, keep_offset: { "t1" => 0 })],
        note: "a.rb: nothing"
      )

      result = described_class.call(conversation, request, actor: "model", now: now)

      expect(result.batch_id).to match(/\Ab[0-9a-f]{4}\z/)
      expect(result.stored).to eq(%w[t1 t2])
      expect(result.refused).to be_empty
      edit = Samagotchi::LLMContextEdit.on(conversation[2])["t1"]
      expect(edit).to have_attributes(kind: :forget, by: "model", note: "a.rb: nothing",
                                      batch: result.batch_id, applied_at: nil)
      expect(edit.keep).to eq([[1, 2]])
      expect(edit.keep_offset).to eq(0)
    end

    it "refuses a ref that names no entry, without storing anything for it" do
      request = described_class::Request.new(
        ops: [described_class::Op.new(kind: :forget, refs: %w[t1 t99])], note: "n"
      )

      result = described_class.call(conversation, request, actor: "model", now: now)

      expect(result.stored).to eq(%w[t1])
      expect(result.refused).to eq([Samagotchi::LLMContextBatch::Refused.new(id: "t99", why: "no output with that id in context")])
    end

    it "requires a note" do
      request = described_class::Request.new(
        ops: [described_class::Op.new(kind: :forget, refs: %w[t1])], note: ""
      )

      expect { described_class.call(conversation, request, actor: "model", now: now) }
        .to raise_error(ArgumentError, /notes required/)
    end
  end

  describe ".call with a drop" do
    it "saves an applied drop with its was, and the weigh it asked for" do
      old = { "kind" => "forget", "note" => "totals", "by" => "model", "staged_at" => now, "applied_at" => now }
      conversation[2][:edits] = { "t1" => old }
      request = described_class::Request.new(
        ops: [described_class::Op.new(kind: :drop, refs: %w[t1], was: { "t1" => old })], note: ""
      )

      result = described_class.call(conversation, request, actor: "user", now: now,
                                    weigh: ->(_pairs) { [432, 234] })

      expect(result.freed_chars).to eq(432)
      expect(result.tail_chars).to eq(234)
      edit = Samagotchi::LLMContextEdit.on(conversation[2])["t1"]
      expect(edit).to have_attributes(kind: :drop, by: "user", batch: result.batch_id,
                                      applied_at: now, was: old)
    end
  end

  describe ".call with a restore" do
    it "takes the edit off and puts back the was it held" do
      old = { "kind" => "forget", "note" => "totals", "by" => "model", "staged_at" => now, "applied_at" => now }
      drop = { "kind" => "drop", "note" => "", "by" => "user", "staged_at" => now, "applied_at" => now,
               "was" => old, "batch" => "bdead" }
      conversation[2][:edits] = { "t1" => drop }
      request = described_class::Request.new(
        ops: [described_class::Op.new(kind: :restore, refs: %w[t1])], note: ""
      )

      result = described_class.call(conversation, request, actor: "user", now: now)

      expect(result.restored).to eq(%w[t1])
      expect(conversation[2][:edits]).to eq("t1" => old)
    end

    it "takes a step's SELF edit off with one of its outputs of the same batch (the safe form after)" do
      drop = described_class::Request.new(ops: [described_class::Op.new(kind: :drop, refs: %w[step:t1])], note: "dup")
      batch_id = described_class.call(conversation, drop, actor: "plugin:loop-guard", now: now).batch_id
      expect(conversation[1][:edits].keys).to eq(["self"])

      restore = described_class::Request.new(ops: [described_class::Op.new(kind: :restore, refs: %w[t1])], note: "")
      described_class.call(conversation, restore, actor: "user", now: now)

      expect(conversation[1]).not_to have_key(:edits)
      expect(conversation[2]).not_to have_key(:edits)
      expect(batch_id).to match(/\Ab/)
    end

    it "leaves a SELF edit of another batch on the step's model entry" do
      conversation[1][:edits] = { "self" => { "kind" => "drop", "note" => "x", "by" => "user", "staged_at" => now,
                                              "applied_at" => now, "batch" => "bother" } }
      conversation[2][:edits] = { "t1" => { "kind" => "drop", "note" => "", "by" => "user", "staged_at" => now,
                                            "applied_at" => now, "batch" => "bmine" } }
      restore = described_class::Request.new(ops: [described_class::Op.new(kind: :restore, refs: %w[t1])], note: "")
      described_class.call(conversation, restore, actor: "user", now: now)

      expect(conversation[1][:edits].keys).to eq(["self"])
      expect(conversation[2]).not_to have_key(:edits)
    end

    it "refuses a ref that holds no edit" do
      request = described_class::Request.new(
        ops: [described_class::Op.new(kind: :restore, refs: %w[t2])], note: ""
      )

      result = described_class.call(conversation, request, actor: "user", now: now)

      expect(result.restored).to be_empty
      expect(result.refused.map(&:id)).to eq(["t2"])
    end
  end

  describe ".call under dry_run" do
    it "stores nothing and still answers what it would do" do
      request = described_class::Request.new(
        ops: [described_class::Op.new(kind: :forget, refs: %w[t1])], note: "n", dry_run: true
      )

      result = described_class.call(conversation, request, actor: "model", now: now)

      expect(result.stored).to eq(%w[t1])
      expect(conversation[2]).not_to have_key(:edits)
      expect(result.batch_id).to match(/\Ab[0-9a-f]{4}\z/)
    end
  end

  describe ".call with no ops" do
    it "raises" do
      expect { described_class.call(conversation, described_class::Request.new(ops: [], note: "n"), actor: "model", now: now) }
        .to raise_error(ArgumentError, /ops needed/)
    end
  end
end
