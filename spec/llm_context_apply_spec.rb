# frozen_string_literal: true

require "spec_helper"
require "samagotchi/llm_context_apply"
require "samagotchi/kernel_loop"
require "samagotchi/llm/chat_loop"
require "tmpdir"
require_relative "support/fake_chat_adapter"
require_relative "support/test_kernel"

RSpec.describe Samagotchi::LLMContextApply do
  let(:now) { "2026-10-07T18:00:00.000Z" }
  let(:root) { "/work/shop" }
  let(:head) { { role: "system", content: "You are chi." } }
  let(:big) { (1..200).map { |n| "#{n}: line #{n} of the cart" }.join("\n") }
  let(:small) { (1..10).map { |n| "#{n}: line #{n}" }.join("\n") }

  def call(id, name, args) = { id: "c#{id}", name: name, arguments: args }
  def model(*calls) = { role: "model", content: "", tool_calls: calls }
  def result(id, name, text) = { role: "tool_response", content: "[#{name}]\n#{text}", tool_call_id: "c#{id}", tool_ids: ["t#{id}"] }
  def read(id, path, text) = [model(call(id, "read", { "path" => path })), result(id, "read", text)]

  def edit(id, path)
    [model(call(id, "edit", { "path" => path, "old_text" => "a", "new_text" => "b" })), result(id, "edit", "Edited #{path}")]
  end

  def run(conversation, rule:, moment: :request, protect_steps: 0, top_bucket: false, changes: true, overflow: false, **edge)
    described_class.run!(conversation, layers: [:stale], rule: rule, moment: moment, protect_steps: protect_steps,
                                       top_bucket: top_bucket, root: root, now: now, changes: changes,
                                       overflow: overflow, **edge)
  end

  def applied_ids(conversation)
    conversation.flat_map { |entry| Samagotchi::LLMContextEdit.on(entry).values.select(&:applied?).map(&:id) }
  end

  # t1 a big read a later read superseded, t3 a big read an edit (t4) superseded, then a long tail.
  def session(tail: [])
    [head, { role: "user", content: "go" }, *read(1, "lib/cart.rb", big), *read(2, "lib/cart.rb", big),
     *read(3, "lib/tax.rb", big), *edit(4, "lib/tax.rb"), *tail]
  end

  it "does nothing without a layer" do
    conversation = session

    outcome = described_class.run!(conversation, layers: [], rule: :next_request, moment: :turn_end, protect_steps: 0)

    expect(outcome).to eq(described_class::Outcome.none)
    expect(applied_ids(conversation)).to be_empty
  end

  it "stages a past a layer switched on mid-session (/llm-context) finds as one batch, applied when the rule lets it" do
    conversation = session(tail: read(5, "lib/tax.rb", big))

    held = run(conversation, rule: :turn_end)
    expect([held.applied, held.staged]).to eq([[], 2])
    expect(applied_ids(conversation)).to be_empty

    expect(run(conversation, rule: :turn_end, moment: :turn_end).applied.map(&:id)).to eq(%w[t1 t3])
  end

  it "stubs only a read a later read superseded unless edit-driven stubs are on (llm_context.stale_edits)" do
    conversation = session

    expect(run(conversation, rule: :turn_end, moment: :turn_end, changes: false).applied.map(&:id)).to eq(%w[t1])
    expect(run(conversation, rule: :turn_end, moment: :turn_end, changes: false)).to eq(described_class::Outcome.none)
  end

  it "measures a payoff batch once" do
    allow(described_class).to receive(:sent_chars).and_call_original

    run(session, rule: :payoff)

    expect(described_class).to have_received(:sent_chars).exactly(3).times
  end

  describe "next_request" do
    it "applies a read a later read superseded at once, and stages one only an edit superseded until turn end" do
      conversation = session

      outcome = run(conversation, rule: :next_request)

      expect(outcome.applied.map(&:id)).to eq(%w[t1])
      expect(outcome.applied.first).to have_attributes(applied_at: now, note: "lib/cart.rb: superseded by a later read")
      expect(outcome).to have_attributes(staged: 1, why: :next_request)
      expect(applied_ids(conversation)).to eq(%w[t1])

      expect(run(conversation, rule: :next_request, moment: :turn_end)).to have_attributes(staged: 0, why: :turn_end)
      expect(applied_ids(conversation)).to eq(%w[t1 t3])
      stub = Samagotchi::LLMContextEdit.on(conversation[7])["t3"]
      expect(stub.note).to eq("lib/tax.rb: superseded by a later edit")
    end
  end

  describe "turn_end" do
    it "stages everything at a request, saving nothing, and applies it all in one batch at turn end" do
      conversation = session

      expect(run(conversation, rule: :turn_end)).to have_attributes(applied: [], staged: 2, why: nil)
      expect(conversation.select { |entry| entry.key?(:edits) }).to be_empty

      outcome = run(conversation, rule: :turn_end, moment: :turn_end)

      expect(outcome.applied.map(&:id)).to eq(%w[t1 t3])
      expect(outcome.freed_chars).to be > (2 * big.length) - 200
      expect(run(conversation, rule: :turn_end, moment: :turn_end)).to eq(described_class::Outcome.none)
    end
  end

  describe "payoff" do
    it "applies the batch at a request once it frees at least the tail it makes the server read again" do
      conversation = session

      outcome = run(conversation, rule: :payoff)

      expect(outcome.why).to eq(:payoff)
      expect(outcome.freed_chars).to be >= outcome.tail_chars
      expect(applied_ids(conversation)).to eq(%w[t1 t3])
    end

    it "holds it back while the tail is longer, measured, until turn end" do
      tail = (5..8).flat_map { |id| read(id, "lib/other#{id}.rb", big) }
      conversation = session(tail: tail)

      outcome = run(conversation, rule: :payoff)

      expect(outcome).to have_attributes(applied: [], staged: 2, why: :held)
      expect(outcome.tail_chars).to be > outcome.freed_chars
      expect(applied_ids(conversation)).to be_empty
      expect(run(conversation, rule: :payoff, moment: :turn_end).why).to eq(:turn_end)
      expect(applied_ids(conversation)).to eq(%w[t1 t3])
    end

    it "applies it anyway in the top bucket" do
      conversation = session(tail: (5..8).flat_map { |id| read(id, "lib/other#{id}.rb", big) })

      # The batch frees 2*big, tail is 4*big reads, so freed/tail = 2/4 = 0.5 >= 0.1
      expect(run(conversation, rule: :payoff, top_bucket: true).why).to eq(:top_bucket)
      expect(applied_ids(conversation)).to eq(%w[t1 t3])
    end

    it "in the top bucket, holds a tiny stale batch (frees less than tail/10)" do
      # Use the session pattern but with a huge tail so freed/tail < 1/10
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      conversation = session(tail: huge_tail)

      outcome = run(conversation, rule: :payoff, top_bucket: true)

      expect(outcome).to have_attributes(applied: [], staged: 2, why: :held)
      expect(outcome.freed_chars).to be < outcome.tail_chars / 10
      expect(applied_ids(conversation)).to be_empty
    end

    it "in the top bucket, applies a stale batch that frees at least tail/10" do
      # freed >= tail/10 means it applies
      conversation = session(tail: (5..8).flat_map { |id| read(id, "lib/other#{id}.rb", big) })

      outcome = run(conversation, rule: :payoff, top_bucket: true)

      # The batch frees 2*big, tail is 4*big reads, so freed/tail = 2/4 = 0.5 >= 0.1
      expect(outcome.why).to eq(:top_bucket)
      expect(outcome.freed_chars).to be >= outcome.tail_chars / 10
      expect(applied_ids(conversation)).to eq(%w[t1 t3])
    end

    it "in the top bucket, applies a tiny batch at the window's edge, and holds it at the budget's" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      conversation = session(tail: huge_tail)

      expect(run(conversation, rule: :payoff, top_bucket: true, edge: :budget)).to have_attributes(applied: [], why: :held)
      outcome = run(conversation, rule: :payoff, top_bucket: true, edge: :window)

      expect(outcome.why).to eq(:top_bucket)
      expect(applied_ids(conversation)).to eq(%w[t1 t3])
    end

    it "in the top bucket, never holds a model forget (kind: :forget, by: model)" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      conversation = session(tail: huge_tail)
      # A realistic model forget: kind :forget, by LLMContextForget::BY, layers include :forget
      Samagotchi::LLMContextEdit.store(conversation[3], Samagotchi::LLMContextEdit.new(
        id: "t1", kind: :forget, note: "model chose", by: Samagotchi::LLMContextForget::BY,
        staged_at: now, applied_at: nil
      ))

      described_class.run!(conversation, layers: %i[stale forget], rule: :payoff, moment: :request,
                                         protect_steps: 0, top_bucket: true, root: root, now: now, changes: true)

      # Model forgets always apply in top bucket
      expect(applied_ids(conversation)).to include("t1")
    end

    it "in the top bucket, never holds a user forget (kind: :forget, by: user actor)" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      conversation = session(tail: huge_tail)
      # A user forget from /edits: kind :forget, by a user actor
      Samagotchi::LLMContextEdit.store(conversation[3], Samagotchi::LLMContextEdit.new(
        id: "t1", kind: :forget, note: "user chose", by: "user",
        staged_at: now, applied_at: nil
      ))

      described_class.run!(conversation, layers: %i[stale forget], rule: :payoff, moment: :request,
                                         protect_steps: 0, top_bucket: true, root: root, now: now, changes: true)

      # User forgets always apply in top bucket
      expect(applied_ids(conversation)).to include("t1")
    end

    it "below the top bucket, payoff is unchanged" do
      # Same as the existing payoff test: no tail, so freed >= tail applies
      conversation = session

      outcome = run(conversation, rule: :payoff, top_bucket: false)

      expect(outcome.why).to eq(:payoff)
      expect(applied_ids(conversation)).to eq(%w[t1 t3])
    end

    it "at turn end, everything applies regardless of top bucket" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      conversation = session(tail: huge_tail)

      outcome = run(conversation, rule: :payoff, top_bucket: true, moment: :turn_end)

      expect(outcome.why).to eq(:turn_end)
      expect(applied_ids(conversation)).to eq(%w[t1 t3])
    end
  end

  describe "hard_edge" do
    it "holds below the edge at a request and at turn end, and applies at the window's edge" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      conversation = session(tail: huge_tail)

      expect(run(conversation, rule: :hard_edge)).to have_attributes(applied: [], staged: 2, why: :held)
      expect(applied_ids(conversation)).to be_empty
      expect(run(conversation, rule: :hard_edge, moment: :turn_end)).to have_attributes(applied: [], staged: 2, why: :held)
      expect(applied_ids(conversation)).to be_empty

      expect(run(conversation, rule: :hard_edge, edge: :window).why).to eq(:hard_edge)
      expect(applied_ids(conversation)).to eq(%w[t1 t3])
    end

    it "at the budget's edge, holds a tiny stale batch and applies one that frees at least tail/10" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      expect(run(session(tail: huge_tail), rule: :hard_edge, edge: :budget)).to have_attributes(applied: [], staged: 2, why: :held)

      outcome = run(session(tail: read(5, "lib/other.rb", big)), rule: :hard_edge, edge: :budget)
      expect(outcome).to have_attributes(why: :hard_edge, staged: 0)
    end

    it "at the budget's edge, a user forget takes the whole batch with it, however small" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      conversation = session(tail: huge_tail)
      Samagotchi::LLMContextEdit.store(conversation[3], Samagotchi::LLMContextEdit.new(
        id: "t1", kind: :forget, note: "user chose", by: "user", staged_at: now, applied_at: nil
      ))

      outcome = described_class.run!(conversation, layers: %i[stale forget], rule: :hard_edge, moment: :request, edge: :budget,
                                                   protect_steps: 0, root: root, now: now, changes: true)

      expect(outcome).to have_attributes(why: :hard_edge, staged: 0)
      expect(applied_ids(conversation)).to eq(%w[t1 t3])
    end

    it "applies the whole queue when a model forget is staged, and holds for a user forget" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      conversation = session(tail: huge_tail)
      Samagotchi::LLMContextEdit.store(conversation[3], Samagotchi::LLMContextEdit.new(
        id: "t1", kind: :forget, note: "model chose", by: Samagotchi::LLMContextForget::BY,
        staged_at: now, applied_at: nil
      ))

      outcome = described_class.run!(conversation, layers: %i[stale forget], rule: :hard_edge, moment: :request,
                                                   protect_steps: 0, root: root, now: now, changes: true)

      expect(outcome).to have_attributes(why: :hard_edge, staged: 0)
      expect(applied_ids(conversation)).to eq(%w[t1 t3])

      conversation = session(tail: huge_tail)
      Samagotchi::LLMContextEdit.store(conversation[3], Samagotchi::LLMContextEdit.new(
        id: "t1", kind: :forget, note: "user chose", by: "user",
        staged_at: now, applied_at: nil
      ))
      outcome = described_class.run!(conversation, layers: %i[stale forget], rule: :hard_edge, moment: :request,
                                                   protect_steps: 0, root: root, now: now, changes: true)
      expect(outcome).to have_attributes(applied: [], staged: 2, why: :held)
    end

    it "applies everything after a context overflow, under every rule" do
      %i[payoff next_request turn_end hard_edge].each do |rule|
        conversation = session

        outcome = run(conversation, rule: rule, overflow: true)

        expect(outcome).to have_attributes(why: :overflow, staged: 0)
        expect(applied_ids(conversation)).to eq(%w[t1 t3])
      end
    end
  end

  describe "protect_steps" do
    it "keeps every read of a file the last steps edited: an earlier range the edit falls in too (review H1)" do
      ranged = lambda do |id, first, last|
        [model(call(id, "read", { "path" => "lib/a.rb", "start_line" => first, "end_line" => last })), result(id, "read", big)]
      end
      conversation = [head, { role: "user", content: "go" }, *ranged.call(1, 1, 100), *ranged.call(2, 300, 305),
                      *edit(3, "lib/a.rb")]

      expect(run(conversation, rule: :payoff, protect_steps: 3).applied).to be_empty
      expect(run(conversation, rule: :payoff, moment: :turn_end, protect_steps: 3).applied).to be_empty
    end

    it "keeps a protected read's edit saved unapplied staged too" do
      conversation = session
      Samagotchi::LLMContextEdit.store(conversation[7], Samagotchi::LLMContextEdit.new(
        id: "t3", kind: :stale, note: "kept for later", by: "chi",
        staged_at: now, applied_at: nil
      ))

      outcome = run(conversation, rule: :turn_end, moment: :turn_end, protect_steps: 3)

      expect(outcome.applied.map(&:id)).to eq(%w[t1])
    end

    it "never stubs the latest read of a file the last steps edited, at turn end either, until the steps pass" do
      conversation = session

      outcome = run(conversation, rule: :turn_end, moment: :turn_end, protect_steps: 3)

      expect(outcome.applied.map(&:id)).to eq(%w[t1])
      expect(outcome.staged).to eq(0)

      conversation.concat((5..7).flat_map { |id| read(id, "lib/other#{id}.rb", small) })
      expect(run(conversation, rule: :turn_end, moment: :turn_end, protect_steps: 3).applied.map(&:id)).to eq(%w[t3])
    end
  end

  it "applies a later layer's edit saved unapplied, as staged" do
    conversation = session
    Samagotchi::LLMContextEdit.store(conversation[3], Samagotchi::LLMContextEdit.new(
      id: "t1", kind: :stale, note: "kept for later", by: "chi",
      staged_at: now, applied_at: nil
    ))

    outcome = run(conversation, rule: :turn_end, moment: :turn_end, protect_steps: 3)

    expect(outcome.applied.map { |edit| [edit.id, edit.note] }).to eq([["t1", "kept for later"]])
  end

  it "keeps the entries it doesn't apply to, and replaces an entry's edits Hash, never changes it" do
    conversation = session
    shared = { "t9" => { "kind" => "stale", "note" => "x", "applied_at" => now } }
    conversation[3][:edits] = shared

    run(conversation, rule: :next_request)

    expect(shared.keys).to eq(%w[t9])
    expect(conversation[3][:edits].keys).to eq(%w[t9 t1])
  end

  # Both loops' call (KernelLoop#apply_llm_context!, ChatLoop#apply_llm_context!):
  # the run, its log line and its ✂ row.
  describe ".apply!" do
    def resolved(rule = :next_request, layers: [:stale])
      Samagotchi::LLMContextStrategy::Resolved.new(layers: layers, strategy: layers, source: :config, apply: rule,
                                                   protect_steps: 0, stale_edits: true)
    end

    before do
      allow(Dir).to receive(:pwd).and_return(root)
      allow(Samagotchi::Log).to receive(:info)
      allow(Samagotchi::Log).to receive(:warn)
    end

    it "changes nothing without a strategy, or under none" do
      conversation = session
      expect(described_class.apply!(conversation, nil)).to eq(described_class::Outcome.none)
      none = Samagotchi::LLMContextStrategy::Resolved.new(layers: [], strategy: :none, source: :config)
      expect(described_class.apply!(conversation, none)).to eq(described_class::Outcome.none)
      expect(applied_ids(conversation)).to be_empty
      expect(Samagotchi::Log).not_to have_received(:info)
    end

    it "applies the batch, rebases the context, logs llm_context_apply with the model and emits the ✂ row" do
      conversation = session
      context = instance_double(Samagotchi::ContextStatus, top_bucket?: false, edited!: nil)
      rows = []

      outcome = described_class.apply!(conversation, resolved, context: context, emit: ->(row) { rows << row }, model: "m1")

      expect(outcome.applied.map(&:id)).to eq(["t1"])
      expect(context).to have_received(:edited!)
      expect(Samagotchi::Log).to have_received(:info).with(
        :model, "llm_context_apply",
        rule: :next_request, at: :request, why: :next_request, applied: 1, ids: "t1", staged: outcome.staged,
        freed: (outcome.freed_chars / Samagotchi::TokenUsage::CHARS_PER_TOKEN).ceil,
        tail: (outcome.tail_chars / Samagotchi::TokenUsage::CHARS_PER_TOKEN).ceil, model: "m1",
        entry: 3
      )
      expect(rows).to eq([Samagotchi::LLMContextNotice.event(conversation, outcome, moment: :request)])
    end

    it "logs and emits nothing for the warm-up's copy, and a row that fails never breaks the request" do
      warm = session
      described_class.apply!(warm, resolved, warmup: true, emit: ->(_row) { raise "never" })
      expect(applied_ids(warm)).to eq(["t1"])
      expect(Samagotchi::Log).not_to have_received(:info)

      described_class.apply!(session, resolved, emit: ->(_row) { raise IOError, "gone" })
      expect(Samagotchi::Log).to have_received(:warn).with(:model, "llm_context_notice_failed", error: "IOError", message: "gone")
    end

    it "hard_edge through apply!: a batch that would be held under 1/10 applies at est_pct >= 95, held at 90" do
      # A stale batch with tiny freed and big tail (would be held under 1/10)
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      window = Samagotchi::ContextWindow::Resolved.new(tokens: 1_000, source: :config)
      conversation = session(tail: huge_tail)

      # est_pct 95 (hard edge): applies. 3800 chars / 4 = 950 tokens / 1000 = 95%
      context95 = Samagotchi::ContextStatus.new
      context95.observe(3_800, iteration_index: 0, window: window)
      outcome95 = described_class.apply!(conversation, resolved(:payoff), context: context95)
      expect(outcome95.why).to eq(:top_bucket)
      expect(outcome95.applied.map(&:id)).to eq(%w[t1 t3])

      # est_pct 90 (not hard edge): held. 3600 chars / 4 = 900 tokens / 1000 = 90%
      conversation2 = session(tail: huge_tail)
      context90 = Samagotchi::ContextStatus.new
      context90.observe(3_600, iteration_index: 0, window: window)
      outcome90 = described_class.apply!(conversation2, resolved(:payoff), context: context90)
      expect(outcome90).to have_attributes(applied: [], staged: 2, why: :held)
      expect(applied_ids(conversation2)).to be_empty
    end

    it "logs a held batch once when the hold starts, not on every request" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      conversation = session(tail: huge_tail)
      window = Samagotchi::ContextWindow::Resolved.new(tokens: 1_000, source: :config)
      # 3500 chars / 4 = 875 tokens / 1000 = 87.5% — top bucket (80plus), below hard edge (95%)
      context = Samagotchi::ContextStatus.new
      context.observe(3_500, iteration_index: 0, window: window)

      # First request: hold starts, logs once
      outcome1 = described_class.apply!(conversation, resolved(:payoff), context: context, model: "m1")
      expect(outcome1).to have_attributes(applied: [], staged: 2, why: :held)
      expect(Samagotchi::Log).to have_received(:info).with(
        :model, "llm_context_apply",
        rule: :payoff, at: :request, why: :held, applied: 0, ids: "", staged: 2,
        freed: (outcome1.freed_chars / Samagotchi::TokenUsage::CHARS_PER_TOKEN).ceil,
        tail: (outcome1.tail_chars / Samagotchi::TokenUsage::CHARS_PER_TOKEN).ceil,
        model: "m1", entry: anything
      ).once

      # Second request in the same hold: no second log
      described_class.apply!(conversation, resolved(:payoff), context: context, model: "m1")
      expect(Samagotchi::Log).to have_received(:info).with(
        :model, "llm_context_apply",
        rule: :payoff, at: :request, why: :held, applied: 0, ids: "", staged: 2,
        freed: anything, tail: anything, model: "m1", entry: anything
      ).once

      # After an apply (turn end clears the hold), a new conversation's hold logs again
      described_class.apply!(conversation, resolved(:payoff), context: context, moment: :turn_end, model: "m1")
      conversation2 = session(tail: huge_tail)
      described_class.apply!(conversation2, resolved(:payoff), context: context, model: "m1")
      expect(Samagotchi::Log).to have_received(:info).with(
        :model, "llm_context_apply",
        rule: :payoff, at: :request, why: :held, applied: 0, ids: "", staged: 2,
        freed: anything, tail: anything, model: "m1", entry: anything
      ).twice
    end

    it "tracks the held log per ContextStatus: a hold in one session does not silence another's" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      window = Samagotchi::ContextWindow::Resolved.new(tokens: 1_000, source: :config)
      # 3500 chars / 4 = 875 tokens / 1000 = 87.5% — top bucket, below hard edge
      context_a = Samagotchi::ContextStatus.new
      context_a.observe(3_500, iteration_index: 0, window: window)
      context_b = Samagotchi::ContextStatus.new
      context_b.observe(3_500, iteration_index: 0, window: window)

      # A hold in session A logs once
      described_class.apply!(session(tail: huge_tail), resolved(:payoff), context: context_a, model: "m1")
      expect(Samagotchi::Log).to have_received(:info).with(
        :model, "llm_context_apply", rule: :payoff, at: :request, why: :held,
        applied: 0, ids: "", staged: 2, freed: anything, tail: anything, model: "m1", entry: anything
      ).once

      # A hold in session B also logs (its own context, not silenced by A)
      described_class.apply!(session(tail: huge_tail), resolved(:payoff), context: context_b, model: "m1")
      expect(Samagotchi::Log).to have_received(:info).with(
        :model, "llm_context_apply", rule: :payoff, at: :request, why: :held,
        applied: 0, ids: "", staged: 2, freed: anything, tail: anything, model: "m1", entry: anything
      ).twice
    end

    it "does not log a held batch with no context" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      conversation = session(tail: huge_tail)

      outcome = described_class.apply!(conversation, resolved(:payoff), context: nil, model: "m1")

      expect(outcome.why).to eq(:held)
      expect(Samagotchi::Log).not_to have_received(:info)
    end

    it "hard_edge: estimates the prompt about to be sent itself, so a turn's first request at 95% applies" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      window = Samagotchi::ContextWindow::Resolved.new(tokens: 1_000, source: :config)
      # A fresh tracker: no observe yet, no display. 3800 chars / 4 = 950 of 1000 = 95%.
      context = Samagotchi::ContextStatus.new
      expect(context.display).to be_nil

      outcome = described_class.apply!(session(tail: huge_tail), resolved(:hard_edge), context: context,
                                       prompt_chars: 3_800, window: window, model: "m1")

      expect(outcome).to have_attributes(why: :hard_edge, staged: 0)
      # 3600 chars = 90%: held, still with no display.
      context90 = Samagotchi::ContextStatus.new
      outcome90 = described_class.apply!(session(tail: huge_tail), resolved(:hard_edge), context: context90,
                                         prompt_chars: 3_600, window: window, model: "m1")
      expect(outcome90).to have_attributes(applied: [], staged: 2, why: :held)
    end

    it "hard_edge: at 95% of a budget under the window, holds a tiny batch and applies one worth its re-read" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      window = Samagotchi::ContextWindow::Resolved.new(tokens: 1_000, source: :config)
      budget = resolved(:hard_edge).with(budget_tokens: 500)
      # 1900 chars / 4 = 475 of 500 = 95% of the budget (47.5% of the window).
      at = lambda do |conversation, chars|
        described_class.apply!(conversation, budget, context: Samagotchi::ContextStatus.new(llm_context: budget),
                                                     prompt_chars: chars, window: window)
      end
      expect(at.call(session(tail: huge_tail), 1_900)).to have_attributes(applied: [], staged: 2, why: :held)
      worth_it = read(5, "lib/other.rb", big)
      expect(at.call(session(tail: worth_it), 1_900)).to have_attributes(why: :hard_edge, staged: 0)
      # Under the budget's edge it holds, whatever it frees; at 95% of the window (3800 chars) a tiny one goes in.
      expect(at.call(session(tail: worth_it), 1_800).why).to eq(:held)
      expect(at.call(session(tail: huge_tail), 3_800)).to have_attributes(why: :hard_edge, staged: 0)
    end

    it "hard_edge with no prompt to estimate (a forget_outputs call): both edges come from the status line's values" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      window = Samagotchi::ContextWindow::Resolved.new(tokens: 1_000, source: :config)
      budget = resolved(:hard_edge).with(budget_tokens: 500)
      context = Samagotchi::ContextStatus.new(llm_context: budget)

      context.observe(1_900, iteration_index: 0, window: window)
      expect(described_class.apply!(session(tail: huge_tail), budget, context: context).why).to eq(:held)
      context.observe(3_800, iteration_index: 1, window: window)
      expect(described_class.apply!(session(tail: huge_tail), budget, context: context).why).to eq(:hard_edge)
    end

    # A budget is soft: a session can stay over it, and each small stub
    # would cost a near-full re-read (audit r28, report 2 F1).
    %i[hard_edge payoff].each do |rule|
      it "#{rule}: over 95% of a 200K budget in a 1M window, small stale reads wait and go in as one batch" do
        window = Samagotchi::ContextWindow::Resolved.new(tokens: 1_000_000, source: :config)
        budget = resolved(rule).with(budget_tokens: 200_000)
        context = Samagotchi::ContextStatus.new(llm_context: budget)
        page = "x" * 1_000
        conversation = [head, { role: "user", content: "go" }, *read(100, "lib/huge.rb", "y" * 100_000),
                        *(1..8).flat_map { |n| read(n, "lib/s#{n}.rb", page) }, { role: "user", content: "z" * 700_000 }]
        request = lambda do
          chars = Samagotchi::LLMContextView.chars(conversation)
          outcome = described_class.apply!(conversation, budget, context: context, prompt_chars: chars, window: window)
          context.observe(chars, iteration_index: 1, window: window)
          outcome
        end
        request.call
        expect(context.display[:est_pct]).to be > 95

        outcomes = (1..8).map do |n|
          conversation.concat(read(10 + n, "lib/s#{n}.rb", page))
          request.call
        end
        expect(outcomes.map { |outcome| [outcome.applied.size, outcome.staged, outcome.why] })
          .to eq((1..8).map { |n| [0, n, :held] })

        conversation.concat(read(200, "lib/huge.rb", "y" * 100_000))
        expect(request.call).to have_attributes(staged: 0, why: rule == :payoff ? :top_bucket : :hard_edge)
        expect(applied_ids(conversation).size).to eq(9)
      end
    end

    it "payoff: the turn's end still applies a batch the budget's edge held" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      budget = resolved(:payoff).with(budget_tokens: 500)
      context = Samagotchi::ContextStatus.new(llm_context: budget)
      context.observe(1_900, iteration_index: 0, window: Samagotchi::ContextWindow::Resolved.new(tokens: 1_000, source: :config))
      conversation = session(tail: huge_tail)

      expect(described_class.apply!(conversation, budget, context: context).why).to eq(:held)
      expect(described_class.apply!(conversation, budget, moment: :turn_end)).to have_attributes(why: :turn_end, staged: 0)
    end

    it "hard_edge: the hold logs once, as payoff's does" do
      huge_tail = (5..20).flat_map { |id| read(id, "lib/big#{id}.rb", big * 10) }
      window = Samagotchi::ContextWindow::Resolved.new(tokens: 1_000, source: :config)
      context = Samagotchi::ContextStatus.new

      outcome = described_class.apply!(session(tail: huge_tail), resolved(:hard_edge), context: context,
                                       prompt_chars: 3_600, window: window, model: "m1")
      expect(outcome).to have_attributes(applied: [], staged: 2, why: :held)
      expect(Samagotchi::Log).to have_received(:info).with(
        :model, "llm_context_apply", rule: :hard_edge, at: :request, why: :held, applied: 0, ids: "", staged: 2,
        freed: anything, tail: anything, model: "m1", entry: anything
      ).once

      described_class.apply!(session(tail: huge_tail), resolved(:hard_edge), context: context,
                             prompt_chars: 3_600, window: window, model: "m1")
      expect(Samagotchi::Log).to have_received(:info).with(
        :model, "llm_context_apply", rule: :hard_edge, at: :request, why: :held,
        applied: 0, ids: "", staged: 2, freed: anything, tail: anything, model: "m1", entry: anything
      ).once
    end

    it "hard_edge with context.status off acts as payoff, and says so once" do
      described_class.instance_variable_set(:@hard_edge_status_warned, false)
      saved = ENV["SAMAGOTCHI_CONTEXT_STATUS"]
      ENV["SAMAGOTCHI_CONTEXT_STATUS"] = "false"
      begin
        context = Samagotchi::ContextStatus.new
        expect(context.enabled?).to be(false)
        # Freed >= tail here: payoff applies; hard_edge without an estimate would hold.
        outcome = described_class.apply!(session, resolved(:hard_edge), context: context, model: "m1")
      ensure
        ENV["SAMAGOTCHI_CONTEXT_STATUS"] = saved
      end

      expect(outcome.why).to eq(:payoff)
      expect(Samagotchi::Log).to have_received(:info).with(
        :model, "llm_context_apply", rule: :payoff, at: :request, why: :payoff,
        applied: anything, ids: anything, staged: anything, freed: anything, tail: anything, model: "m1",
        entry: anything
      )
      expect(Samagotchi::Log).to have_received(:warn).with(:config, "config_warning",
                                                           echo: /hard_edge.*context\.status.*payoff/).once
    end

    it "hard_edge with context.status off acts as payoff at turn end and in the warm-up, with no context" do
      described_class.instance_variable_set(:@hard_edge_status_warned, false)
      saved = ENV["SAMAGOTCHI_CONTEXT_STATUS"]
      ENV["SAMAGOTCHI_CONTEXT_STATUS"] = "false"
      begin
        # No context: a turn end (and the warm-up's copy) still sees the
        # class-level setting, so neither holds like hard_edge would.
        turn_end = described_class.apply!(session, resolved(:hard_edge), moment: :turn_end, model: "m1")
        warm = described_class.apply!(session, resolved(:hard_edge), warmup: true, model: "m1")
      ensure
        ENV["SAMAGOTCHI_CONTEXT_STATUS"] = saved
      end

      expect(turn_end).to have_attributes(why: :turn_end, staged: 0)
      expect(turn_end.applied.map(&:id)).to eq(%w[t1 t3])
      expect(warm).to have_attributes(why: :payoff, staged: 0)
      expect(warm.applied.map(&:id)).to eq(%w[t1 t3])
      expect(Samagotchi::Log).to have_received(:warn).with(:config, "config_warning",
                                                           echo: /hard_edge.*context\.status.*payoff/).once
    end
  end

  describe "in the loops" do
    let(:dir) { Dir.mktmpdir("chi-apply") }
    let(:file) { File.join(dir, "cart.rb").tap { |path| File.write(path, "#{big}\n") } }
    let(:others) { (1..3).map { |n| File.join(dir, "o#{n}.rb").tap { |path| File.write(path, "x\n") } } }

    after { FileUtils.remove_entry(dir) }

    def strategy(rule, protect_steps: 3, stale_edits: true)
      Samagotchi::LLMContextStrategy::Resolved.new(layers: [:stale], strategy: [:stale], source: :config, apply: rule,
                                                   protect_steps: protect_steps, stale_edits: stale_edits)
    end

    def qwen_call(name, params)
      body = params.map { |key, value| "<parameter=#{key}>\n#{value}\n</parameter>" }.join("\n")
      "<tool_call>\n<function=#{name}>\n#{body}\n</function>\n</tool_call>"
    end

    # A run's turn under +llm_context+, on test_kernel's tools (the built-ins).
    def under(llm_context)
      run_context(settings: Samagotchi::LLM::TurnSettings.none.with(llm_context: llm_context),
                  tools: Samagotchi::Tools::Builtins.default)
    end

    # The native loop on +steps+ (the model's answers in order): the prompts sent, the result, the kernel;
    # the stream's events in +events+.
    def native(llm_context, steps, events: [])
      sent = []
      client = test_client
      allow(client).to receive(:complete) do |prompt, on_chunk: nil, **|
        sent << prompt
        text = steps.shift
        on_chunk&.call(content: text, payload: { "content" => text })
        text
      end
      kernel = test_kernel(client: client, profile: Samagotchi::ModelProfile.qwen36)
      [sent, kernel.run([head, { role: "user", content: "go" }], max_iterations: 10, context: under(llm_context),
                                                                   on_stream_event: ->(event) { events << event }), kernel]
    end

    def read_twice = [qwen_call("read", "path" => file), qwen_call("read", "path" => file), "Done."]

    def stub_line = "[read] #{file}: superseded by a later read"

    # +conversation+, which ended on a read, with the same read once more:
    # what waits for a trim after a turn that failed with nothing waiting
    # (with trims waiting it asks again: llm_context_overflow_retry_spec).
    def read_again(conversation)
      call, output = conversation.last(2).map(&:dup)
      call[:tool_calls] = call[:tool_calls].map { |made| made.merge(id: "again") } if call[:tool_calls]
      output[:tool_call_id] = "again" if output[:tool_call_id]
      [*conversation, call, output.merge(tool_ids: ["t2"])]
    end

    it "next_request: the stub reaches the request after the second read" do
      sent, = native(strategy(:next_request), read_twice)

      expect(sent.map { |prompt| prompt.include?(stub_line) }).to eq([false, false, true])
    end

    def rows(events) = events.select { |event| event[:type] == :llm_context_edited }

    it "shows each applied batch as one ✂ row: next_request before the request that sends it, turn_end before the end" do
      events = []
      native(strategy(:next_request), read_twice, events: events)
      expect(rows(events).map { |row| [row[:moment], row[:why], row[:groups].map { |group| group[:kind] }] })
        .to eq([%w[request next_request] + [%w[stale]]])
      expect(rows(events).first[:text]).to start_with("✂ stubbed 1 stale read · frees ~")
      third = events.each_index.select { |at| events[at][:type] == :generation_started }[2]
      expect(events.index(rows(events).first)).to be < third

      events = []
      _, result, kernel = native(strategy(:turn_end), read_twice, events: events)
      expect(rows(events).map { |row| row[:moment] }).to eq(%w[turn_end])
      expect(rows(events).first[:text]).to end_with("(at turn end)")

      # The warm-up applies on its own copy: no row.
      allow(Samagotchi::LLMContextNotice).to receive(:event).and_call_original
      kernel.warmup_prompt(result.conversation.map { |entry| entry.except(:edits) }, llm_context: strategy(:turn_end))
      expect(Samagotchi::LLMContextNotice).not_to have_received(:event)
    end

    it "shows no row for a batch payoff holds back, only at turn end, nor without a strategy" do
      events = []
      native(strategy(:payoff), read_twice, events: events)
      expect(rows(events).map { |row| row[:moment] }).to eq(%w[turn_end])

      events = []
      native(nil, read_twice, events: events)
      expect(rows(events)).to be_empty
    end

    it "rebases the turn's context estimate on the request that sends an applied batch" do
      edited = 0
      allow_any_instance_of(Samagotchi::ContextStatus).to receive(:edited!).and_wrap_original do |original|
        edited += 1
        original.call
      end

      native(strategy(:next_request), read_twice)

      expect(edited).to eq(1)
    end

    it "turn_end: no request of the turn has it; the turn's result does, and the warm-up warms it" do
      sent, result, kernel = native(strategy(:turn_end), read_twice)

      expect(sent.none? { |prompt| prompt.include?(stub_line) }).to be(true)
      first = result.conversation.find { |entry| entry[:role] == "tool_response" }
      expect(Samagotchi::LLMContextEdit.on(first).values.map(&:applied?)).to eq([true])
      expect(kernel.warmup_prompt(result.conversation, llm_context: strategy(:turn_end)).first).to include(stub_line)
    end

    it "payoff: holds a read-driven stub back (its tail is longer) until turn end" do
      sent, result, = native(strategy(:payoff), read_twice)

      expect(sent.none? { |prompt| prompt.include?(stub_line) }).to be(true)
      expect(result.conversation.count { |entry| entry.key?(:edits) }).to eq(1)
    end

    it "after a context overflow, the next request applies the held batch under turn_end" do
      sent = []
      client = test_client
      calls = 0
      allow(client).to receive(:complete) do |prompt, on_chunk: nil, **|
        calls += 1
        sent << prompt
        if calls == 2
          raise Samagotchi::LLM::BadRequest.new("main: HTTP 400: too long", host: "main", status: 400,
                                                context_overflow: true)
        end

        text = qwen_call("read", "path" => file)
        on_chunk&.call(content: text, payload: { "content" => text })
        text
      end
      kernel = test_kernel(client: client, profile: Samagotchi::ModelProfile.qwen36)
      partial = nil
      begin
        kernel.run([head, { role: "user", content: "go" }], max_iterations: 10, context: under(strategy(:turn_end)))
      rescue Samagotchi::LLM::BadRequest => e
        partial = e.partial_conversation
      end
      expect(partial).not_to be_nil

      # A read staged since (turn_end holds it): the next turn's first
      # request sends the stub, though its rule is turn_end.
      allow(client).to receive(:complete) do |prompt, on_chunk: nil, **|
        sent << prompt
        on_chunk&.call(content: "Done.", payload: { "content" => "Done." })
        "Done."
      end
      kernel.run(read_again(partial), max_iterations: 10, context: under(strategy(:turn_end)))

      expect(sent.last).to include(stub_line)
    end

    it "payoff: applies an edit-driven stub mid-turn once protect_steps have passed and it frees more than the tail" do
      steps = [qwen_call("read", "path" => file),
               qwen_call("edit", "path" => file, "old_text" => "1: line 1 of the cart", "new_text" => "1: one"),
               *others.map { |other| qwen_call("read", "path" => other) }, "Done."]
      stub = "[read] #{file}: superseded by a later edit"

      sent, = native(strategy(:payoff), steps)

      expect(sent.map { |prompt| prompt.include?(stub) }).to eq([false, false, false, false, false, true])
    end

    it "stubs no read an edit superseded with stale_edits off (the default)" do
      steps = [qwen_call("read", "path" => file),
               qwen_call("edit", "path" => file, "old_text" => "1: line 1 of the cart", "new_text" => "1: one"), "Done."]

      _, result, = native(strategy(:turn_end, protect_steps: 0, stale_edits: false), steps)

      expect(result.conversation.count { |entry| entry.key?(:edits) }).to eq(0)
    end

    it "leaves a turn that ran out of steps on an empty-answer retry as it was (not answered)" do
      _, result, = native(strategy(:turn_end), [qwen_call("read", "path" => file), qwen_call("read", "path" => file), "", ""])
      expect(result.conversation.count { |entry| entry.key?(:edits) }).to eq(1)

      sent = []
      client = test_client
      steps = [qwen_call("read", "path" => file), qwen_call("read", "path" => file), ""]
      allow(client).to receive(:complete) do |prompt, on_chunk: nil, **|
        sent << prompt
        text = steps.shift || ""
        on_chunk&.call(content: text, payload: { "content" => text })
        text
      end
      kernel = test_kernel(client: client, profile: Samagotchi::ModelProfile.qwen36)
      cut_short = kernel.run([head, { role: "user", content: "go" }], max_iterations: 3, context: under(strategy(:turn_end)))

      expect(cut_short.conversation.count { |entry| entry.key?(:edits) }).to eq(0)
    end

    it "keeps the latest read of a file the last steps edited, at turn end too" do
      steps = [qwen_call("read", "path" => file),
               qwen_call("edit", "path" => file, "old_text" => "1: line 1 of the cart", "new_text" => "1: one"), "Done."]

      _, kept, = native(strategy(:turn_end), steps.dup)
      File.write(file, "#{big}\n")
      _, stubbed, = native(strategy(:turn_end, protect_steps: 0), steps)

      expect(kept.conversation.count { |entry| entry.key?(:edits) }).to eq(0)
      expect(stubbed.conversation.count { |entry| entry.key?(:edits) }).to eq(1)
    end

    it "leaves a turn that ran out of steps mid-task as it was" do
      _, result, = native(strategy(:turn_end), read_twice)
      expect(result.conversation.count { |entry| entry.key?(:edits) }).to eq(1)

      sent = []
      client = test_client
      allow(client).to receive(:complete) do |prompt, on_chunk: nil, **|
        sent << prompt
        text = qwen_call("read", "path" => file)
        on_chunk&.call(content: text, payload: { "content" => text })
        text
      end
      kernel = test_kernel(client: client, profile: Samagotchi::ModelProfile.qwen36)
      exhausted = kernel.run([head, { role: "user", content: "go" }], max_iterations: 3, context: under(strategy(:turn_end)))

      expect(exhausted).to be_exhausted
      expect(exhausted.conversation.count { |entry| entry.key?(:edits) }).to eq(0)
    end

    # The pending overflow flag (LLMContextOverflow), through each loop:
    # +attempt+ runs one turn on the example's loop, its steps :read, a
    # text, :stop, :cut, an error, or [:read or a text, how it ended]
    # ({used:, window_exceeded:}, a length stop). [the first request had the stub,
    # the ✂ rows' whys, the conversation as it ended].
    shared_examples "the overflow flag" do
      let(:start) { [head, { role: "user", content: "go" }] }
      let(:overflow) do
        Samagotchi::LLM::BadRequest.new("main: HTTP 400: too long", host: "main", status: 400, context_overflow: true)
      end
      let(:unavailable) { Samagotchi::LLM::ServerError.new("main: HTTP 503", host: "main", status: 503) }
      let(:held) { read_again(attempt(start, [:read, overflow]).last) }

      around do |example|
        saved = ENV.fetch("SAMAGOTCHI_RETRY_EMPTY_ANSWER", nil)
        ENV["SAMAGOTCHI_RETRY_EMPTY_ANSWER"] = "0"
        example.run
      ensure
        ENV["SAMAGOTCHI_RETRY_EMPTY_ANSWER"] = saved
      end

      it "stays through a request that fails, and goes once one succeeds" do
        expect(attempt(held, [unavailable]).first).to be(true)
        expect(attempt(held, ["Done."]).first).to be(true)
        expect(attempt(held, ["Done."]).first).to be(false)
      end

      it "stays through a user's Stop and a plugin's cut" do
        expect(attempt(held, [:stop]).first).to be(true)
        expect(attempt(held, [:cut]).first).to be(true)
        expect(attempt(held, ["Done."]).first).to be(true)
        expect(attempt(held, ["Done."]).first).to be(false)
      end

      it "goes after an empty reply (the server took the prompt)" do
        expect(attempt(held, [""]).first).to be(true)
        expect(attempt(held, ["Done."]).first).to be(false)
      end

      it "is set by a tool-call reply a full window cut, not by one the output cap cut" do
        expect(attempt(start, [:read, [:read, { used: 99_000 }], "Done."])[1]).to eq(%w[overflow])
        expect(attempt(start, [:read, [:read, { used: 50_000 }], "Done."])[1]).to eq(%w[turn_end])
      end

      { "a text" => "The cart", "an empty" => "" }.each do |kind, text|
        it "is set by #{kind} reply a full window cut, for the next turn" do
          _, rows, conversation = attempt(start, [:read, :read, [text, { used: 99_000 }]], rule: :hard_edge)
          expect(rows).to be_empty
          expect(attempt([*conversation, { role: "user", content: "go on" }], ["Done."], rule: :hard_edge)[1]).to eq(%w[overflow])
        end
      end

      it "is not set by a text the output cap cut" do
        _, _, conversation = attempt(start, [:read, :read, ["The cart", { used: 50_000 }]], rule: :hard_edge)
        expect(attempt([*conversation, { role: "user", content: "go on" }], ["Done."], rule: :hard_edge)[1]).to be_empty
      end
    end

    # One turn of +run+ (messages, controller, on_event → the result), as "the overflow flag" reads it.
    def attempted(sent)
      events = []
      first = sent.size
      conversation = begin
        yield(Samagotchi::CancellationController.new, ->(event) { events << event }).conversation
      rescue Samagotchi::LLM::ProviderError => e
        e.partial_conversation
      end
      [sent[first], rows(events).map { |row| row[:why] }, conversation]
    end

    # What :stop and :cut do to the running generation.
    def interrupt(step, controller)
      step == :stop ? controller.cancel!(:manual) : controller.cancel_generation!(:hook, Samagotchi::Cut.hook(by: "guard", reason: "loop"))
      raise Samagotchi::LLM::RequestCancelled, controller.reason
    end

    describe "the native loop's overflow flag" do
      let(:steps) { [] }
      let(:sent) { [] }
      let(:controllers) { [] }
      let(:kernel) do
        client = test_client
        allow(client).to receive(:complete) do |prompt, on_chunk: nil, **|
          sent << prompt.include?(stub_line)
          step, ended = steps.shift
          raise step if step.is_a?(Exception)

          interrupt(step, controllers.last) if %i[stop cut].include?(step)
          text = step == :read ? qwen_call("read", "path" => file) : step
          payload = { "content" => text }
          payload.merge!("n_ctx" => 100_000, "usage" => { "prompt_tokens" => ended[:used] - 10, "completion_tokens" => 10 }) if ended
          on_chunk&.call(content: text, payload: payload, finish_reason: ended ? "length" : "stop")
          text
        end
        test_kernel(client: client, profile: Samagotchi::ModelProfile.qwen36)
      end

      def attempt(messages, queue, rule: :turn_end)
        steps.replace(queue)
        attempted(sent) do |controller, on_event|
          controllers << controller
          kernel.run(messages, max_iterations: 10, context: under(strategy(rule)), cancel_controller: controller,
                               on_stream_event: on_event)
        end
      end

      it_behaves_like "the overflow flag"
    end

    describe "the chat loop's overflow flag" do
      let(:steps) { [] }
      let(:sent) { [] }
      let(:controllers) { [] }
      let(:window) { 100_000 }
      let(:chat_loop) do
        adapter = FakeChatAdapter.new(lambda { |**|
          step, ended = steps.shift
          interrupt(step, controllers.last) if %i[stop cut].include?(step)
          next step if step.is_a?(Exception)

          reply = step == :read ? FakeChatAdapter.tools(["c#{sent.size}", "read", { "path" => file }]) : FakeChatAdapter.text(step)
          next reply unless ended

          reply.with(finish_reason: "length", **ended.slice(:window_exceeded),
                     usage: Samagotchi::LLM::Usage.new(prompt_tokens: ended[:used] - 10, completion_tokens: 10, source: :server))
        })
        allow(adapter).to receive(:chat).and_wrap_original do |original, **request|
          sent << request[:messages].any? { |message| message[:content] == stub_line }
          original.call(**request)
        end
        Samagotchi::LLM::ChatLoop.new(kernel: test_kernel, adapter: adapter).tap do |loop_|
          loop_.client = double("client", context_window: window)
        end
      end

      def attempt(messages, queue, rule: :turn_end)
        steps.replace(queue)
        attempted(sent) do |controller, on_event|
          controllers << controller
          chat_loop.complete(messages: messages, model_name: "m", max_iterations: 10, context: under(strategy(rule)),
                             cancel_controller: controller, on_stream_event: on_event)
        end
      end

      it_behaves_like "the overflow flag"

      context "with a configured window far above what the provider takes" do
        let(:window) { 1_000_000 }

        it "is set by the provider's own word that the window was full" do
          start = [head, { role: "user", content: "go" }]
          expect(attempt(start, [:read, [:read, { used: 9_000 }], "Done."])[1]).to eq(%w[turn_end])
          expect(attempt(start, [:read, [:read, { used: 9_000, window_exceeded: true }], "Done."])[1]).to eq(%w[overflow])
        end
      end
    end

    # forget_outputs runs through the kernel in a chat turn too, so both
    # loops must read one flag.
    describe "a forget_outputs call in a chat turn" do
      def forgetful(rule) = strategy(rule, protect_steps: 0).with(layers: %i[stale forget], strategy: %i[stale forget])

      let(:reads) do
        (1..6).map do |n|
          path = File.join(dir, "f#{n}").tap { |name| File.write(name, n.to_s * 2_000) }
          FakeChatAdapter.tools(["r#{n}", "read", { "path" => path }])
        end
      end

      def forget_call(n) = FakeChatAdapter.tools(["g#{n}", "forget_outputs", { "ids" => ["t#{n}"], "note" => "seen" }])

      # The chat turn's forget results and its ✂ rows' whys, on +kernel+.
      def forgets(kernel, rule, *steps)
        events = []
        loop_ = Samagotchi::LLM::ChatLoop.new(kernel: kernel, adapter: FakeChatAdapter.new(*reads, *steps, FakeChatAdapter.text("Done.")))
        loop_.client = double("client", context_window: 100_000)
        result = loop_.complete(messages: [head, { role: "user", content: "go" }], model_name: "m", max_iterations: 20,
                                context: under(forgetful(rule)), on_stream_event: ->(event) { events << event })
        lines = result.conversation.filter_map { |entry| entry[:content][/^forgot t\d+: (applied|staged until the turn ends)/] }
        [lines, rows(events).map { |row| row[:why] }]
      end

      it "waits for the turn's end once a chat request succeeded after the native loop's overflow" do
        client = test_client
        allow(client).to receive(:complete)
          .and_raise(Samagotchi::LLM::BadRequest.new("main: HTTP 400: too long", host: "main", status: 400, context_overflow: true))
        kernel = test_kernel(client: client)
        expect { kernel.run([head, { role: "user", content: "hi" }], max_iterations: 1) }.to raise_error(Samagotchi::LLM::BadRequest)

        expect(forgets(kernel, :payoff, forget_call(1), forget_call(2)))
          .to eq([["forgot t1: staged until the turn ends", "forgot t2: staged until the turn ends"], %w[turn_end]])
      end

      it "says applied when the reply that made it was cut by a full window" do
        full = forget_call(1).with(finish_reason: "length", usage: Samagotchi::LLM::Usage.new(prompt_tokens: 98_990, completion_tokens: 10,
                                                                                              source: :server))

        expect(forgets(test_kernel, :turn_end, full)).to eq([["forgot t1: applied"], %w[overflow]])
      end
    end

    describe "the chat loop" do
      def chat(llm_context, events: [])
        adapter = FakeChatAdapter.new(FakeChatAdapter.tools(["c1", "read", { "path" => file }]),
                                      FakeChatAdapter.tools(["c2", "read", { "path" => file }]),
                                      FakeChatAdapter.text("Done."))
        result = Samagotchi::LLM::ChatLoop.new(kernel: test_kernel, adapter: adapter)
                                          .complete(messages: [head, { role: "user", content: "go" }], model_name: "m",
                                                    max_iterations: 5, on_stream_event: ->(event) { events << event },
                                                    context: under(llm_context))
        stubbed = adapter.requests.map do |request|
          request[:messages].any? { |message| message[:tool_call_id] == "c1" && message[:content] == stub_line }
        end
        [stubbed, result]
      end

      it "estimates the context from what the view sends: a stub counts, not the output it stands for" do
        observed = []
        allow_any_instance_of(Samagotchi::ContextStatus).to receive(:observe).and_wrap_original do |original, chars, **opts|
          observed << chars
          original.call(chars, **opts)
        end

        chat(strategy(:next_request))
        stubbed = observed.dup
        observed.clear
        chat(nil)

        expect(stubbed.last).to be < observed.last - big.length + 200
      end

      it "shows each applied batch as one ✂ row, at the request or at turn end" do
        events = []
        chat(strategy(:next_request), events: events)
        expect(rows(events).map { |row| row[:moment] }).to eq(%w[request])

        events = []
        chat(strategy(:turn_end), events: events)
        expect(rows(events).map { |row| row[:moment] }).to eq(%w[turn_end])
        expect(rows(events).first[:groups].first[:items].map { |item| item[:tool] }).to eq(%w[read])
      end

      it "sends the stub from the next request under next_request, and only from the next turn under turn_end" do
        expect(chat(strategy(:next_request)).first).to eq([false, false, true])

        stubbed, result = chat(strategy(:turn_end))
        expect(stubbed).to eq([false, false, false])
        next_turn = Samagotchi::LLM::ChatLoop.new(kernel: test_kernel, adapter: FakeChatAdapter.new)
        allow(next_turn).to receive(:turn_context).and_return(under(strategy(:turn_end)))
        wire = next_turn.wire_messages(result.conversation)
        expect(wire.find { |message| message[:tool_call_id] == "c1" }[:content]).to eq(stub_line)
      end

      it "hard_edge: a turn's first request applies at 95% of the window" do
        # Two reads already in the history (t1 superseded by t2), so the
        # turn's first request has a batch to apply; a 1000-token window
        # puts the prompt well over 95% of it.
        history = [
          { role: "model", content: "", tool_calls: [{ id: "c1", name: "read", arguments: { "path" => file } }] },
          { role: "tool_response", content: "[read]\n#{big}", tool_call_id: "c1", tool_ids: ["t1"] },
          { role: "model", content: "", tool_calls: [{ id: "c2", name: "read", arguments: { "path" => file } }] },
          { role: "tool_response", content: "[read]\n#{big}", tool_call_id: "c2", tool_ids: ["t2"] },
          { role: "user", content: "now" }
        ]
        adapter = FakeChatAdapter.new(FakeChatAdapter.text("Done."))
        loop_ = Samagotchi::LLM::ChatLoop.new(kernel: test_kernel, adapter: adapter)
        loop_.client = double("client", context_window: 1_000)
        loop_.complete(messages: history, model_name: "m", max_iterations: 5, context: under(strategy(:hard_edge)))

        sent = adapter.requests.first[:messages].find { |message| message[:tool_call_id] == "c1" }
        expect(sent[:content]).to eq(stub_line)
      end

      it "after a context overflow, the next turn's first request applies the held batch under turn_end" do
        adapter = FakeChatAdapter.new(
          FakeChatAdapter.tools(["c1", "read", { "path" => file }]),
          Samagotchi::LLM::BadRequest.new("main: HTTP 400: too long", host: "main", status: 400, context_overflow: true)
        )
        partial = nil
        loop_ = Samagotchi::LLM::ChatLoop.new(kernel: test_kernel, adapter: adapter)
        begin
          loop_.complete(messages: [head, { role: "user", content: "go" }], model_name: "m",
                         max_iterations: 5, context: under(strategy(:turn_end)))
        rescue Samagotchi::LLM::BadRequest => e
          partial = e.partial_conversation
        end
        expect(partial).not_to be_nil

        # The same loop (the Engine keeps one ChatLoop for the session):
        # the overflow flag carries to the next turn's first request.
        next_adapter = FakeChatAdapter.new(FakeChatAdapter.text("Done."))
        loop_.instance_variable_set(:@adapter, next_adapter)
        loop_.complete(messages: read_again(partial), model_name: "m", max_iterations: 5,
                       context: under(strategy(:turn_end)))

        sent = next_adapter.requests.first[:messages].find { |message| message[:tool_call_id] == "c1" }
        expect(sent[:content]).to eq(stub_line)
      end
    end
  end
end
