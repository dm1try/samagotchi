# frozen_string_literal: true

require "samagotchi/testing/rspec"

# The participants bundle's fold: its items are the finished turns, the
# running turn is its state's current_turn and replay, its queue is the
# viewer's own. Core's spikes (spec/participant_projector_spike_spec.rb)
# check it against chi web's show over a recorded session.
RSpec.describe "The participants bundle's fold", :bundle do
  subject(:fold) { fold_class.new }

  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:bundle) { load_bundle(bundle_dir) }
  let(:fold_class) { bundle.namespace::Plugin::Fold }

  def start(id, **fields) = fold.apply({ type: :turn_started, turn_id: id, prompt: "p #{id}", at: "t", **fields })
  def chunk(text) = fold.apply({ type: :generation_chunk, iteration: 1, text: text })
  def finish(id) = fold.apply({ type: :turn_completed, turn_id: id })

  it "keeps the running turn out of the items: it is the state's current_turn and replay" do
    start("t1")
    chunk("one\n")
    finish("t1")
    start("t2", mine: true, author: "p:abc")
    chunk("two\n")
    expect(fold.items.map { |item| item[:content] }).to eq(["p t1", "one\n"])
    expect(fold.state[:status]).to eq("running")
    expect(fold.state[:current_turn]).to eq(turn_id: "t2", prompt: "p t2", at: "t", mine: true, author: "p:abc", blind: false)
    expect(fold.state[:replay].map { |event| event[:type] }).to eq(%i[turn_started generation_chunk])
    finish("t2")
    expect(fold.state.slice(:status, :current_turn, :replay)).to eq(status: "idle", current_turn: nil, replay: [])
    expect(fold.items.size).to eq(4)
  end

  it "settles the turn that just ended in place of what streamed, and a backfill in order" do
    fold.settle("t0", [{ role: "user", content: "zero", turn_id: "t0" }])
    start("t1")
    chunk("streamed\n")
    finish("t1")
    expect(fold.same?("t1", [{ role: "user", content: "p t1", at: "t", turn_id: "t1" },
                             { role: "assistant", content: "streamed", at: "later" }])).to be(true)
    fold.settle("t1", [{ role: "user", content: "p t1", turn_id: "t1" }, { role: "assistant", content: "settled" }])
    expect(fold.items.map { |item| item[:content] }).to eq(["zero", "p t1", "settled"])
    expect(fold.turn("t1").last[:content]).to eq("settled")
    expect(fold.turn_ids).to eq(%w[t0 t1])
  end

  it "settles a Continue's second range under its own key, never on top of the first" do
    start("t1")
    finish("t1")
    fold.settle("t1", [{ role: "user", content: "first" }])
    start("t1", continue: true)
    finish("t1")
    expect(fold.same?("t1~5", [{ role: "assistant", content: "more" }])).to be(false)
    fold.settle("t1~5", [{ role: "assistant", content: "more" }])
    expect(fold.items.map { |item| item[:content] }).to eq(%w[first more])
    expect(fold.turn_ids).to eq(%w[t1 t1~5])
  end

  it "keeps each settled turn's drawing beside its items: the finished turns' drawings, merged; a turn that leaves takes its own" do
    fold.settle("t0", [{ role: "user", content: "zero", turn_id: "t0" }], drawing: { "t0" => { events: [], end: { type: "turn_completed" } } })
    start("t1")
    finish("t1")
    fold.settle("t1", [{ role: "user", content: "p t1", turn_id: "t1" }],
                drawing: { "t1" => { events: [{ "type" => "turn_started" }], end: {} }, "t1~3" => { events: [], end: {} } })
    start("t2")
    expect(fold.drawings.keys).to eq(%w[t0 t1 t1~3])
    fold.settle("t1", [{ role: "user", content: "p t1", turn_id: "t1" }], drawing: nil)
    expect(fold.drawings.keys).to eq(["t0"])
    fold.settle("t1", [{ role: "user", content: "p t1", turn_id: "t1" }], drawing: { "t1" => { events: [], end: {} } })
    expect(fold.retain(%w[t1])).to eq(["t0"])
    expect(fold.drawings.keys).to eq(["t1"])
    expect(fold.dup.drawings).to eq(fold.drawings)
  end

  it "keeps the viewer's own queue: queued, taken back, merged or started" do
    %w[e1 e2 e3].each { |id| fold.apply({ type: :turn_enqueued, enqueued_id: id, prompt: id, author: "p:abc", client_id: "c" }) }
    fold.apply({ type: :turn_enqueued }) # another person's: bare
    fold.apply({ type: :turn_dequeued, enqueued_id: "e1" })
    fold.apply({ type: :input_merged, count: 1, origins: [{ enqueued_id: "e2" }] })
    expect(fold.state[:queued].map { |entry| entry[:enqueued_id] }).to eq(%w[e3])
    start("t9", mine: true, enqueued_id: "e3")
    expect(fold.state[:queued]).to eq([])
  end

  it "folds what it waits for the owner on" do
    start("t1")
    fold.apply({ type: :question_requested, kind: "approval" })
    expect(fold.state[:waiting]).to eq("approval")
    fold.apply({ type: :question_answered })
    expect(fold.state[:waiting]).to be_nil
  end

  it "takes a seed: a running turn joined blind, the queue, what it waits on; its start's repeat replaces it" do
    fold.settle("t0", [{ role: "user", content: "zero" }])
    fold.seed({ status: "running", waiting: "question", current_turn: { turn_id: "t1", prompt: "p t1", automatic: nil },
                queued: [{ enqueued_id: "e1", prompt: "mine" }] })
    expect(fold.state[:current_turn]).to eq(turn_id: "t1", prompt: "p t1", automatic: nil, blind: true)
    expect(fold.state.slice(:status, :waiting)).to eq(status: "running", waiting: "question")
    expect(fold.state[:queued].map { |entry| entry[:enqueued_id] }).to eq(%w[e1])
    chunk("seen after the join\n")
    finish("t1")
    expect(fold.turn_ids).to eq(%w[t0 t1])

    # A seed taken after the feed subscribed: the turn's own start follows.
    fresh = fold_class.new
    fresh.seed({ status: "running", current_turn: { turn_id: "t2" } })
    fresh.apply({ type: :turn_started, turn_id: "t2", prompt: "p t2" })
    fresh.apply({ type: :turn_completed, turn_id: "t2" })
    expect(fresh.items).to eq([{ role: "user", content: "p t2", turn_id: "t2" }])
  end

  it "reads a turn past its replay bound as blind" do
    start("t1")
    (fold_class::MAX_REPLAY + 1).times { chunk("x") }
    expect(fold.state[:replay]).to eq([])
    expect(fold.state[:current_turn][:blind]).to be(true)
  end
end
