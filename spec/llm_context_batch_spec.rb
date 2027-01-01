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

  # Batch ids drawn in this order (the rest of SecureRandom.hex untouched).
  def draw(*ids)
    allow(SecureRandom).to receive(:hex).and_wrap_original do |original, *args|
      args == [2] && !ids.empty? ? ids.shift : original.call(*args)
    end
  end

  def edit(kind, *refs, **fields)
    request = described_class::Request.new(ops: [described_class::Op.new(kind: kind, refs: refs)], note: "n", **fields)
    described_class.call(conversation, request, actor: "user", now: now)
  end

  describe "a batch's id" do
    it "is a b and 4 hex chars" do
      expect(edit(:drop, "t1").batch_id).to match(/\Ab[0-9a-f]{4}\z/)
    end

    it "is drawn again while an edit of the conversation has it: two edits stay two in the list" do
      draw("aaaa", "aaaa", "aaaa", "bbbb")

      expect([edit(:drop, "t1"), edit(:drop, "t2")].map(&:batch_id)).to eq(%w[baaaa bbbbb])
      list = described_class.list(conversation, strategy: Samagotchi::LLMContextView::NONE)
      expect(list.edits.map(&:id)).to eq(%w[baaaa bbbbb])
    end

    it "leaves a restore by id its own edit only" do
      draw("aaaa", "aaaa", "bbbb")
      first = edit(:drop, "t1")
      edit(:drop, "t2")

      expect(edit(:restore, first.batch_id).taken.map { |_index, taken| taken.id }).to eq(%w[t1])
      expect(conversation[2]).not_to have_key(:edits)
      expect(conversation[4][:edits].keys).to eq(%w[t2])
    end

    it "is not that of an edit under a newer one either (its was, which a restore puts back)" do
      draw("aaaa", "bbbb", "cccc", "aaaa", "bbbb", "dddd")
      3.times { edit(:drop, "t1") }

      expect(edit(:drop, "t2").batch_id).to eq("bdddd")
    end

    it "reads the edits of a session file (string or symbol keys)" do
      conversation[2][:edits] = { "t1" => { kind: "drop", batch: "baaaa", was: { "kind" => "forget", "batch" => "bbbbb" } } }
      draw("aaaa", "bbbb", "cccc")

      expect(edit(:drop, "t2").batch_id).to eq("bcccc")
    end

    it "stops drawing after a bound, saving nothing" do
      edit(:drop, "t1")
      taken = conversation[2][:edits]["t1"]["batch"].delete_prefix("b")
      allow(SecureRandom).to receive(:hex).with(2).and_return(taken)

      expect { edit(:drop, "t2") }.to raise_error(/no free edit id/)
      expect(conversation[4]).not_to have_key(:edits)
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

    it "gives a restore of a drop its ✂ row (a restore group), and the agent's restore of a forget none" do
      drop = described_class::Request.new(ops: [described_class::Op.new(kind: :drop, refs: %w[step:t1])], note: "dup")
      described_class.call(conversation, drop, actor: "plugin:loop-guard", now: now)
      conversation[4][:edits] = { "t2" => { "kind" => "forget", "note" => "n", "by" => "model", "staged_at" => now,
                                            "applied_at" => now, "batch" => "bf00d" } }
      rows = []
      restore = ->(ref) { described_class::Request.new(ops: [described_class::Op.new(kind: :restore, refs: [ref])], note: "") }

      described_class.call(conversation, restore.call("t2"), actor: "model", now: now, emit: ->(event) { rows << event })
      expect(rows).to be_empty
      described_class.call(conversation, restore.call("step:t1"), actor: "plugin:loop-guard", now: now, emit: ->(event) { rows << event })

      expect(rows.size).to eq(1)
      expect(rows.last[:groups]).to match([include(kind: "restore", by: "plugin:loop-guard", items: [include(kind: "step")])])
      expect(rows.last[:text]).to eq("✂ loop-guard restored 1 step")
      expect(rows.last).not_to have_key(:batches)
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

  # A native loop's batch: two calls, their outputs joined in one entry
  # (ToolResponse.joined), one id per call.
  describe ".call on a joined entry the view can't split" do
    let(:secret) { "SECRET-A" }
    let(:joined) do
      [{ role: "system", content: "base" },
       { role: "user", content: "go" },
       { role: "model", content: "", tool_calls: [{ id: "c3", name: "read", arguments: { "path" => "a.md" } },
                                                  { id: "c4", name: "execute", arguments: { "command" => "ls" } }] },
       { role: "tool_response", content: "[read]\n#{secret}\n\n---\n\n[x] item\n\n---\n\n[execute]\nfiles",
         tool_ids: %w[t3 t4] },
       { role: "model", content: "done" }]
    end

    def drop(refs, conversation = joined)
      request = described_class::Request.new(ops: [described_class::Op.new(kind: :drop, refs: refs)], note: "")
      described_class.call(conversation, request, actor: "user", now: now)
    end

    def sent(conversation = joined)
      Samagotchi::LLMContextView.new.messages(conversation).reject { |entry| Samagotchi::LLMContextView.left_out?(entry) }
    end

    it "refuses an output it couldn't cut out, so nothing is stored and nothing answered as dropped" do
      result = drop(%w[t4])

      expect(result.stored).to be_empty
      expect(result.refused).to eq([described_class::Refused.new(id: "t4", why: described_class::Refused.text(:uncut))])
      expect(joined[3]).not_to have_key(:edits)
    end

    it "refuses an output whose batch's images can't be told apart by run (no image_counts)" do
      joined[3] = { role: "tool_response", content: "[read]\nA\n\n---\n\n[execute]\nB", tool_ids: %w[t3 t4],
                    images: ["data:image/png;base64,AAAA"] }

      result = drop(%w[t4])

      expect(result.stored).to be_empty
      expect(result.refused.map(&:why)).to eq([described_class::Refused.text(:uncut)])
    end

    it "drops the whole step: it is left out whole, so nothing of it is sent" do
      result = drop(%w[step:t3])

      expect(result.stored).to eq(%w[step:t3])
      expect(sent.map { |entry| entry[:content].to_s }.join).not_to include(secret)
    end

    it "drops an output of a batch the view can split, and the view sends its stub" do
      joined[3] = { role: "tool_response", content: "[read]\n#{secret}\n\n---\n\n[execute]\nfiles", tool_ids: %w[t3 t4] }

      result = drop(%w[t3])

      expect(result.stored).to eq(%w[t3])
      expect(sent.map { |entry| entry[:content].to_s }.join).not_to include(secret)
    end

    it "refuses a forget's first step when its results can't be cut (it keeps its call)" do
      request = described_class::Request.new(ops: [described_class::Op.new(kind: :forget, refs: %w[step:t3])], note: "n")

      result = described_class.call(joined, request, actor: "model", now: now)

      expect(result.stored).to be_empty
      expect(result.refused.map(&:why)).to eq([described_class::Refused.text(:uncut_step)])
    end
  end

  describe ".call with a cut" do
    def cut(texts)
      request = described_class::Request.new(ops: [described_class::Op.new(kind: :cut, refs: texts.keys, texts: texts)], note: "")
      described_class.call(conversation, request, actor: "chi", now: now)
    end

    it "saves each output's own text, applied at once, in one batch" do
      result = cut("t1" => "(one)", "t2" => "(two)")

      expect(result.stored).to eq(%w[t1 t2])
      edits = [conversation[2], conversation[4]].map { |entry| Samagotchi::LLMContextEdit.on(entry).values.first }
      expect(edits).to all(have_attributes(kind: :cut, by: "chi", note: "", applied_at: now, batch: result.batch_id))
      expect(edits.map(&:text)).to eq(["(one)", "(two)"])
      expect(Samagotchi::LLMContextListing.state(edits.first)).to eq("shortened by chi (#{result.batch_id})")
    end

    it "makes no row of its own (the cut's caller does), and its restore takes the whole cut back" do
      result = cut("t1" => "(one)", "t2" => "(two)")
      expect(described_class.notice_event(conversation, result, moment: :request)).to be_nil

      edit(:restore, result.batch_id)
      expect(conversation.none? { |entry| entry.key?(:edits) }).to be(true)
    end

    it "keeps what a drop over it replaced, so the drop's restore is the cut again" do
      cut("t1" => "(one)")
      edit(:drop, "t1")
      edit(:restore, "t1")

      expect(Samagotchi::LLMContextEdit.on(conversation[2])["t1"]).to have_attributes(kind: :cut, text: "(one)")
    end
  end

  describe ".call with no ops" do
    it "raises" do
      expect { described_class.call(conversation, described_class::Request.new(ops: [], note: "n"), actor: "model", now: now) }
        .to raise_error(ArgumentError, /ops needed/)
    end
  end
end
