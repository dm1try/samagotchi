# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "samagotchi/bridge/now_line"
require "samagotchi/last_turn"
require "samagotchi/llm/model_result"

# Where the session stands, as now.json in its folder: the running turn's
# step and the last turn's answer, for chi web's cards.
RSpec.describe Samagotchi::Bridge::NowLine do
  let(:dir) { Dir.mktmpdir("now-line-spec") }
  let(:clock) { [Time.utc(2026, 12, 10, 12, 0, 0)] }
  let(:last_turn) { [nil] }
  let(:line) { described_class.new(dir, last_turn: -> { last_turn.first }, clock: -> { clock.first }) }
  let(:path) { File.join(dir, described_class::FILE) }

  after { FileUtils.rm_rf(dir) }

  def saved = described_class.read(dir)

  def tick(seconds) = clock[0] += seconds

  def tool(iteration, tool: "execute", title: nil, label: nil)
    { type: :tool_call_started, iteration: iteration, tool: tool, title: title, label: label }.compact
  end

  def complete(text, ended_at: "2026-12-10T12:01:00.000+00:00")
    last_turn[0] = Samagotchi::LastTurn.new(outcome: "completed", ended_at: ended_at, seconds: 3.0)
    line.call({ type: :turn_completed, turn_id: "t1", result: Samagotchi::LLM::ModelResult.new(text: text) })
  end

  it "says working at a turn's start, then each step's tool and title" do
    line.call({ type: :turn_started, turn_id: "t1" })
    expect(saved).to eq(phase: "running", turn_id: "t1", at: "2026-12-10T12:00:00.000Z")

    tick(2)
    line.call(tool(1, title: "rspec spec/foo_spec.rb"))
    expect(saved).to include(phase: "running", text: "rspec spec/foo_spec.rb", tool: "execute", turn_id: "t1")

    tick(2)
    line.call(tool(2, tool: "edit", title: "lib/a.rb"))
    expect(saved).to include(text: "edit lib/a.rb", tool: "edit", at: "2026-12-10T12:00:04.000Z")

    tick(2)
    line.call(tool(3, tool: "web_search", label: "Search the web"))
    expect(saved).to include(text: "Search the web", tool: "web_search")
  end

  it "writes once per step (its first call) and moves `at` only when the line changes" do
    line.call({ type: :turn_started, turn_id: "t1" })
    tick(1)
    line.call(tool(1, tool: "read", title: "a.rb"))
    first = File.read(path)
    tick(1)
    line.call(tool(1, tool: "read", title: "b.rb"))
    expect(File.read(path)).to eq(first)

    tick(1)
    line.call(tool(2, tool: "read", title: "a.rb"))
    expect(File.read(path)).to eq(first) # same words: no write, `at` stays
  end

  it "writes once per step however fast the steps come" do
    writes = 0
    allow(Samagotchi::AtomicFile).to(receive(:write).and_wrap_original { |m, *args| m.call(*args).tap { writes += 1 } })
    line.call({ type: :turn_started, turn_id: "t1" })
    20.times do |i|
      line.call(tool(i + 1, title: "step #{i}"))
      3.times { line.call(tool(i + 1, title: "parallel call")) }
      line.call({ type: :generation_chunk })
    end
    expect(writes).to eq(21)
    expect(saved[:text]).to eq("step 19")
  end

  it "ends a completed turn with its answer's first real sentence, tied to its last_turn" do
    line.call({ type: :turn_started, turn_id: "t1" })
    complete("## Summary\n\nDone.\n\n```ruby\nputs 1\n```\n**Fixed the parser** so tabs parse. Then more.")
    expect(saved).to include(phase: "done", text: "Fixed the parser so tabs parse.", turn_id: "t1",
                             ended_at: "2026-12-10T12:01:00.000+00:00")
  end

  it "takes the visible answer: no thought, no list marks, no lead-in, cut to MAX_CHARS" do
    expect(described_class.sentence("<think>secret plan</think>Here is what changed:\n- Added `now.json` to the store.")).to eq(
      "Added now.json to the store."
    )
    long = described_class.sentence("word " * 60)
    expect(long.length).to eq(described_class::MAX_CHARS)
    expect(long).to end_with("…")
    expect(described_class.sentence("| a | b |\n|---|---|\n")).to be_nil
  end

  it "removes the line on a canceled or failed turn, or an answer with nothing to say" do
    line.call({ type: :turn_started, turn_id: "t1" })
    line.call({ type: :turn_canceled, turn_id: "t1" })
    expect(File.exist?(path)).to be(false)

    line.call({ type: :turn_started, turn_id: "t2" })
    line.call({ type: :turn_failed, turn_id: "t2" })
    expect(File.exist?(path)).to be(false)

    line.call({ type: :turn_started, turn_id: "t3" })
    complete("Done.")
    expect(File.exist?(path)).to be(false)
  end

  it "writes no running line for a tool call outside a turn (before the first, after one ends)" do
    line.call(tool(1, title: "stray"))
    expect(File.exist?(path)).to be(false)

    line.call({ type: :turn_started, turn_id: "t1" })
    complete("Tests pass now.")
    line.call(tool(1, title: "stray"))
    expect(saved).to include(phase: "done", text: "Tests pass now.")

    line.call({ type: :turn_started, turn_id: "t2" })
    line.call({ type: :turn_canceled, turn_id: "t2" })
    line.call(tool(1, title: "stray"))
    expect(File.exist?(path)).to be(false)
  end

  it "writes no done line without the turn's last_turn (nothing to tie it to)" do
    line.call({ type: :turn_completed, turn_id: "t1", result: Samagotchi::LLM::ModelResult.new(text: "All good here.") })
    expect(File.exist?(path)).to be(false)
  end

  it "clears a running line as a Bridge starts or stops, and keeps a done line" do
    line.call({ type: :turn_started, turn_id: "t1" })
    line.clear
    expect(File.exist?(path)).to be(false)

    complete("Tests pass now.")
    described_class.new(dir).clear
    expect(saved).to include(phase: "done", text: "Tests pass now.")
  end

  it "never raises into the turn" do
    FileUtils.rm_rf(dir)
    File.write(dir, "a file where the folder was")
    expect { line.call({ type: :turn_started, turn_id: "t1" }) }.not_to raise_error
  ensure
    FileUtils.rm_f(dir)
  end

  it "reads nothing from a missing, torn or foreign file" do
    expect(described_class.read(dir)).to be_nil
    File.write(path, "{")
    expect(described_class.read(dir)).to be_nil
    File.write(path, JSON.generate(phase: "other"))
    expect(described_class.read(dir)).to be_nil
  end
end
