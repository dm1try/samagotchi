# frozen_string_literal: true

require "samagotchi/context_status"
require "samagotchi/llm_context_strategy"
require "samagotchi/toolkit"
require "samagotchi/tools/builtins"
require "samagotchi/tools/tool_index"
require "samagotchi/tools/tool_surface"

RSpec.describe Samagotchi::ContextStatus do
  let(:window) { Samagotchi::ContextWindow::Resolved.new(tokens: 1_000, source: :config) }

  around do |example|
    keys = %w[SAMAGOTCHI_CONTEXT_STATUS SAMAGOTCHI_CONTEXT_CHARS_PER_TOKEN SAMAGOTCHI_CONTEXT_STATUS_THRESHOLDS]
    saved = keys.to_h { |key| [key, ENV[key]] }
    example.run
  ensure
    saved.each { |key, value| ENV[key] = value }
  end

  it "reads the context.* settings once, when it is built" do
    ENV["SAMAGOTCHI_CONTEXT_CHARS_PER_TOKEN"] = "1"
    ENV["SAMAGOTCHI_CONTEXT_STATUS_THRESHOLDS"] = "10,50"
    tracker = described_class.new
    ENV["SAMAGOTCHI_CONTEXT_CHARS_PER_TOKEN"] = "4"
    ENV["SAMAGOTCHI_CONTEXT_STATUS_THRESHOLDS"] = "20,40"
    ENV["SAMAGOTCHI_CONTEXT_STATUS"] = "false"

    event = tracker.observe(600, iteration_index: 0, window: window)

    expect(event[:usage]).to include(estimated_used_tokens: 600, source: "estimate")
    expect(event[:status]).to include("bucket=50plus", "thresholds=10,50")
    expect(tracker.take_guidance[:content]).to start_with("[CONTEXT: about 60% of the context window is in use (estimated; bucket=50plus).")
    expect(tracker.take_guidance).to be_nil
  end

  it "gives the status line's value for used/window tokens, nil with context.status off or without counts" do
    expect(described_class.new.display_for(used_tokens: 4_500, window_tokens: 10_000)).to eq(est_pct: 45.0, bucket: "40plus")
    expect(described_class.new.display_for(used_tokens: nil, window_tokens: 10_000)).to be_nil
    ENV["SAMAGOTCHI_CONTEXT_STATUS"] = "false"
    expect(described_class.new.display_for(used_tokens: 4_500, window_tokens: 10_000)).to be_nil
  end

  it "counts from the conversation's last status line" do
    conversation = [{ role: "system", kind: "context", content: "[CONTEXT: about 45% ... (estimated; bucket=40plus). x]" },
                    { role: "user", content: "hi" }]

    tracker = described_class.new(conversation: conversation)

    # The estimate comes back on every request, even unchanged from the
    # resumed line's bucket — so no guidance line is left for it either.
    expect(tracker.observe(1_800, iteration_index: 0, window: window)).to include(bucket: "40plus")
    expect(tracker.display).to eq(est_pct: 45.0, bucket: "40plus")
    expect(tracker.take_guidance).to be_nil
  end

  it "returns the event every request but the model's line only on a bucket rise" do
    tracker = described_class.new

    # Two unchanged requests both return the event (a fresh estimate each).
    first = tracker.observe(300, iteration_index: 0, window: window)
    second = tracker.observe(360, iteration_index: 1, window: window)
    expect(first).to include(bucket: "under20")
    expect(second).to include(bucket: "under20")
    expect(tracker.take_guidance).to be_nil

    # A rise into a guidance bucket (40plus) leaves a line; a later unchanged
    # request leaves none.
    tracker.observe(1_800, iteration_index: 2, window: window)
    expect(tracker.take_guidance[:content]).to include("[CONTEXT: about 45%")
    tracker.observe(1_860, iteration_index: 3, window: window)
    expect(tracker.take_guidance).to be_nil
  end

  it "leaves no line on a fall, nor for the bucket a legacy session's CONTEXT_STATUS line names" do
    tracker = described_class.new
    [2_500, 1_800].each { |chars| tracker.observe(chars, iteration_index: 0, window: window) }
    expect(tracker.take_guidance[:content]).to include("bucket=60plus")

    legacy = { role: "system", content: "CONTEXT_STATUS window_tokens=1000 est_pct=45.0 bucket=40plus" }
    resumed = described_class.new(conversation: [legacy, { role: "user", content: "more" }])
    expect(resumed.observe(1_800, iteration_index: 0, window: window)).to include(bucket: "40plus")
    expect(resumed.take_guidance).to be_nil
  end

  it "gives no event and no line with context.status off" do
    ENV["SAMAGOTCHI_CONTEXT_STATUS"] = "false"
    tracker = described_class.new

    expect(tracker.observe(3_600, iteration_index: 0, window: window)).to be_nil
    expect(tracker.take_guidance).to be_nil
  end

  it "drops the thresholds that aren't 1 to 99, and sorts the rest" do
    ENV["SAMAGOTCHI_CONTEXT_STATUS_THRESHOLDS"] = "70, 0, 30, abc, 30"

    expect(described_class.new.observe(1_600, iteration_index: 0, window: window)[:status])
      .to include("bucket=30plus", "thresholds=30,70", "context healthy")
  end

  it "words each bucket, fitted to custom thresholds: the top one critical, the first healthy" do
    words = ->(buckets, *thresholds) { buckets.map { |bucket| described_class.guidance(bucket, *thresholds)[/\Acontext (\w+)/, 1] } }

    expect(words.call(%w[under20 20plus 40plus 60plus 80plus])).to eq(%w[healthy healthy moderate elevated critical])
    expect(words.call(%w[under10 10plus 20plus 30plus 50plus 70plus 90plus], [10, 20, 30, 50, 70, 90]))
      .to eq(%w[healthy healthy healthy healthy moderate elevated critical])
    expect(words.call(%w[30plus 60plus 90plus], [30, 60, 90])).to eq(%w[healthy elevated critical])
  end

  it "adds an estimate for what the prompt grew by since the server's count" do
    tracker = described_class.new
    tracker.capture({ "usage" => { "prompt_tokens" => 100, "completion_tokens" => 10 } })
    tracker.generation_done({ total_tokens: 110 }, prompt_chars: 400, image_tokens: 0, window: window)
    expect(tracker.display).to eq(est_pct: 11.0, bucket: "under20")

    tracker.observe(800, iteration_index: 1, window: window)

    expect(tracker.display).to eq(est_pct: 20.0, bucket: "20plus")
  end

  it "estimates a prompt from the server's count, as observe does, once the server has counted" do
    tracker = described_class.new
    tracker.capture({ "usage" => { "prompt_tokens" => 825, "completion_tokens" => 10 } })
    tracker.generation_done({ total_tokens: 835 }, prompt_chars: 2_500, image_tokens: 0, window: window)

    expect(tracker.estimated_pct_for(2_600, window: window)).to eq(85.0)
    tracker.observe(2_600, iteration_index: 1, window: window)
    expect(tracker.display).to eq(est_pct: 85.0, bucket: "80plus")
  end

  it "keeps the window's own share beside the display, a budget or not, and gives it for a prompt about to be sent" do
    budget = Samagotchi::LLMContextStrategy::Resolved.new(layers: [], strategy: :none, source: :config, budget_tokens: 500)
    tracker = described_class.new(llm_context: budget)
    expect(tracker.window_pct).to be_nil
    expect(tracker.estimated_window_pct_for(1_600, window: window)).to eq(40.0)
    expect(tracker.window_pct).to be_nil

    event = tracker.observe(1_600, iteration_index: 0, window: window)
    expect([tracker.window_pct, tracker.display]).to eq([40.0, { est_pct: 80.0, bucket: "80plus" }])
    expect(event[:usage].keys).to eq(%i[window_tokens window_source estimated_used_tokens estimated_remaining_tokens
                                        estimated_pct source])

    # The window the server reports wins, before and after a generation.
    counts = tracker.capture({ "n_ctx" => 2_000, "usage" => { "prompt_tokens" => 400, "completion_tokens" => 50 } })
    tracker.generation_done(counts, prompt_chars: 1_600, image_tokens: 0, window: window)
    expect(tracker.window_pct).to eq(22.5)
    expect(tracker.estimated_window_pct_for(2_000, window: window)).to eq(25.0)
  end

  it "gives no window share with context.status off" do
    ENV["SAMAGOTCHI_CONTEXT_STATUS"] = "false"
    tracker = described_class.new
    tracker.observe(1_600, iteration_index: 0, window: window)
    tracker.generation_done({ total_tokens: 450 }, prompt_chars: 1_600, image_tokens: 0, window: window)

    expect([tracker.window_pct, tracker.estimated_window_pct_for(1_600, window: window)]).to eq([nil, nil])
  end

  it "keeps the last counted request, which the next tracker's first estimate counts from" do
    tracker = described_class.new
    expect(tracker.last_count).to be_nil
    counts = tracker.capture({ "usage" => { "prompt_tokens" => 300, "completion_tokens" => 10 } })
    tracker.generation_done(counts, prompt_chars: 600, image_tokens: 100, window: window)
    expect(tracker.last_count).to eq(chars: 600, text_tokens: 200)

    following = described_class.new(last_count: tracker.last_count)
    following.observe(900, iteration_index: 0, window: window)
    expect(following.display).to match(est_pct: be_within(0.001).of(27.5), bucket: "20plus")
    described_class.new.tap { |fresh| fresh.observe(900, iteration_index: 0, window: window) }.then do |fresh|
      expect(fresh.display).to eq(est_pct: 22.5, bucket: "20plus")
    end
  end

  it "keeps no count without chars and text tokens" do
    tracker = described_class.new
    tracker.generation_done({ prompt_tokens: 100, total_tokens: 110 }, prompt_chars: 600, image_tokens: 100, window: window)
    tracker.generation_done({ prompt_tokens: 100, total_tokens: 110 }, prompt_chars: 0, image_tokens: 0, window: window)

    expect(tracker.last_count).to be_nil
  end

  describe "a turn's first estimate, from the last turn's count" do
    let(:window) { Samagotchi::ContextWindow::Resolved.new(tokens: 200_000, source: :config) }
    # A small first turn: 4K chars, 11K tokens, 10K of them tool schemas.
    let(:tracker) { described_class.new(last_count: { chars: 4_000, text_tokens: 11_000 }) }

    it "adds a long prompt's own chars to it, not the schemas once more per char" do
      expect(tracker.estimated_window_pct_for(84_000, window: window)).to eq(15.5)
    end

    it "gives the same number for the same prompt, so there is no dip at a turn's start" do
      expect(tracker.estimated_pct_for(4_000, window: window)).to eq(5.5)
    end

    it "scales down for a shorter prompt" do
      expect(tracker.estimated_pct_for(2_000, window: window)).to eq(2.75)
    end

    it "adds the images' estimate" do
      expect(tracker.estimated_pct_for(4_000, window: window, image_tokens: 1_000)).to eq(6.0)
    end
  end

  it "leaves no line for a request asked again (line: false), whose rise still counts" do
    tracker = described_class.new
    expect(tracker.observe(1_700, iteration_index: 0, window: window, line: false)[:bucket]).to eq("40plus")
    expect(tracker.take_guidance).to be_nil

    tracker.observe(1_700, iteration_index: 1, window: window)
    expect(tracker.take_guidance).to be_nil
  end

  it "says whether the status line's value is in the top bucket" do
    tracker = described_class.new
    expect(tracker).not_to be_top_bucket

    tracker.observe(3_000, iteration_index: 0, window: window)
    expect(tracker).not_to be_top_bucket
    tracker.observe(3_300, iteration_index: 1, window: window)
    expect(tracker).to be_top_bucket
  end

  it "tracks the held-log flag: set by mark_held_logged!, cleared by edited!" do
    tracker = described_class.new
    expect(tracker).not_to be_held_logged

    tracker.mark_held_logged!
    expect(tracker).to be_held_logged

    tracker.edited!
    expect(tracker).not_to be_held_logged
  end

  it "takes what an applied edit removed off the server's count until the next one, instead of holding it" do
    tracker = described_class.new
    tracker.capture({ "usage" => { "prompt_tokens" => 600, "completion_tokens" => 10 } })
    tracker.generation_done({ total_tokens: 610 }, prompt_chars: 2_400, image_tokens: 0, window: window)

    tracker.observe(1_200, iteration_index: 1, window: window)
    expect(tracker.display).to eq(est_pct: 60.0, bucket: "60plus")

    tracker.edited!
    tracker.observe(1_200, iteration_index: 2, window: window)
    expect(tracker.display).to eq(est_pct: 30.0, bucket: "20plus")

    tracker.capture({ "usage" => { "prompt_tokens" => 320, "completion_tokens" => 10 } })
    tracker.generation_done({ total_tokens: 330 }, prompt_chars: 1_200, image_tokens: 0, window: window)
    tracker.observe(1_000, iteration_index: 3, window: window)
    expect(tracker.display).to eq(est_pct: 32.0, bucket: "20plus")
  end

  describe "under a budget (llm_context.budget_tokens)" do
    def strategy(budget, layers = [:stale])
      Samagotchi::LLMContextStrategy::Resolved.new(layers: layers, strategy: layers, source: :config, budget_tokens: budget)
    end

    it "counts the buckets against the budget, or the window when that is smaller" do
      tracker = described_class.new(llm_context: strategy(500))

      event = tracker.observe(1_600, iteration_index: 0, window: window)

      expect(event[:usage]).to include(window_tokens: 500, estimated_used_tokens: 400, estimated_pct: 80.0)
      expect(tracker).to be_top_bucket
      expect(described_class.new(llm_context: strategy(5_000)).display_for(used_tokens: 400, window_tokens: 1_000))
        .to eq(est_pct: 40.0, bucket: "40plus")
      expect(described_class.new(llm_context: strategy(nil)).display_for(used_tokens: 400, window_tokens: 1_000))
        .to eq(est_pct: 40.0, bucket: "40plus")
      expect(described_class.new(llm_context: strategy(500)).display_for(used_tokens: 400, window_tokens: 1_000))
        .to eq(est_pct: 80.0, bucket: "80plus")
    end

    it "under none, names the budget, not the window, and asks nothing the model has no tool for" do
      none = ->(budget) { Samagotchi::LLMContextStrategy::Resolved.new(layers: [], strategy: :none, source: :config, budget_tokens: budget) }
      big = Samagotchi::ContextWindow::Resolved.new(tokens: 128_000, source: :config)
      tracker = described_class.new(llm_context: none.call(64_000))

      event = tracker.observe(204_800, iteration_index: 0, window: big)

      expect(tracker.take_guidance[:content]).to eq(
        "[CONTEXT: about 80% of the context budget (64k tokens) is in use (estimated; bucket=80plus). " \
        "context budget critical — avoid large outputs and re-reads, delegate broad work to subagents]"
      )
      expect(event[:status]).to include("guidance=context budget critical")
      lower = described_class.new(llm_context: none.call(64_000))
      lower.observe(102_400, iteration_index: 0, window: big)
      expect(lower.take_guidance[:content]).to start_with("[CONTEXT: about 40% of the context budget (64k tokens) is in use")
        .and end_with("context moderate — prefer targeted and range reads over full-file dumps]")
      # A budget over the window: the window counts, and the line says so.
      window_counted = described_class.new(llm_context: none.call(500_000))
      window_counted.observe(409_600, iteration_index: 0, window: big)
      expect(window_counted.take_guidance[:content]).to start_with("[CONTEXT: about 80% of the context window is in use")
        .and end_with("context critical — write a short handoff note (state, next step), avoid large outputs, delegate broad work to subagents]")
    end
  end

  describe "the advice to delegate" do
    # The turn's tools on +toolkit+, with the tool index as a session has it.
    def surface(toolkit, **changes)
      registry = Samagotchi::Tools::Builtins.registry
      index = Samagotchi::Tools::ToolIndex.new
      index.declare(registry)
      registry.toolkit = Samagotchi::Toolkit.new(name: toolkit, **changes).resolve(Samagotchi::Toolkit.kits)
      index.refresh!
      Samagotchi::Tools::ToolSurface.for(registry)
    end

    # The end of the top bucket's line and of its status.
    def advice(surface, budget: nil)
      budgeted = budget && Samagotchi::LLMContextStrategy::Resolved.new(layers: [], strategy: :none, source: :config, budget_tokens: budget)
      tracker = described_class.new(surface: surface, llm_context: budgeted)
      event = tracker.observe(3_600, iteration_index: 0, window: window)
      [tracker.take_guidance[:content], event[:status]].map { |text| text[/context (budget )?critical.*?(?=\]?\z)/] }.uniq
    end

    it "is given where delegate is declared (full) or reached through call_tool (lean)" do
      expect(surface("lean").declared_names).not_to include("delegate")
      [surface("full"), surface("lean"), nil].each do |tools|
        expect(advice(tools)).to eq(["context critical — write a short handoff note (state, next step), avoid large outputs, " \
                                     "delegate broad work to subagents"])
      end
    end

    it "is left out where delegate can't be called: on child, or removed" do
      [surface("child"), surface("lean", remove: ["delegate"]), surface("lean", remove: ["call_tool"])].each do |tools|
        expect(advice(tools)).to eq(["context critical — write a short handoff note (state, next step), avoid large outputs"])
        expect(advice(tools, budget: 500)).to eq(["context budget critical — avoid large outputs and re-reads"])
      end
    end
  end

  describe "under the forget layer: tiered offers of forget_outputs" do
    let(:forget) { Samagotchi::LLMContextStrategy::Resolved.new(layers: %i[stale forget], strategy: %i[stale forget], source: :config) }

    def line(tracker) = tracker.take_guidance&.dig(:content)

    it "mid-turn: the readout alone on a rise below the top, the compact offer on a rise into the top" do
      tracker = described_class.new(llm_context: forget)
      tracker.observe(400, iteration_index: 1, window: window)
      expect(line(tracker)).to be_nil

      tracker.observe(1_700, iteration_index: 2, window: window)
      expect(line(tracker)).to eq("[CONTEXT: ~425/1k tokens in use (bucket=40plus).]")
      tracker.observe(2_500, iteration_index: 3, window: window)
      expect(line(tracker)).to eq("[CONTEXT: ~625/1k tokens in use (bucket=60plus).]")
      tracker.observe(3_300, iteration_index: 4, window: window)
      expect(line(tracker)).to eq("[CONTEXT: ~825/1k tokens in use (bucket=80plus). Compact settled outputs now with " \
                                  "forget_outputs: keep what you'll still edit against; don't wipe.]")
    end

    it "at a turn's start: offers to tidy once, again only after a readout alone, and never \"forget now\"" do
      first = described_class.new(llm_context: forget)
      first.observe(2_500, iteration_index: 0, window: window)
      offer = first.take_guidance
      expect(offer[:content]).to eq("[CONTEXT: ~625/1k tokens in use (bucket=60plus). Finish the unit of work in flight, " \
                                    "then tidy once with forget_outputs: settled outputs, with a note that carries what " \
                                    "they established.]")

      offered = described_class.new(conversation: [offer], llm_context: forget)
      offered.observe(2_600, iteration_index: 0, window: window)
      expect(line(offered)).to be_nil

      readout = { role: "system", kind: "context", content: "[CONTEXT: ~625/1k tokens in use (bucket=60plus).]" }
      after_readout = described_class.new(conversation: [readout], llm_context: forget)
      after_readout.observe(2_600, iteration_index: 0, window: window)
      expect(line(after_readout)).to include("tidy once with forget_outputs")
      expect([offer[:content], line(first)].compact.join).not_to match(/forget (now|everything)/i)
    end

    it "over the budget: the compact offer at every turn's start" do
      budgeted = Samagotchi::LLMContextStrategy::Resolved.new(layers: %i[stale forget], strategy: %i[stale forget],
                                                              source: :config, budget_tokens: 500)
      offer = described_class.new(llm_context: budgeted).tap { |t| t.observe(2_400, iteration_index: 0, window: window) }
                             .take_guidance
      expect(offer[:content]).to start_with("[CONTEXT: ~600/500 tokens in use, over the budget (bucket=80plus). Compact")

      again = described_class.new(conversation: [offer], llm_context: budgeted)
      again.observe(2_400, iteration_index: 0, window: window)
      expect(line(again)).to include("over the budget")
      again.observe(2_500, iteration_index: 1, window: window)
      expect(line(again)).to be_nil
    end
  end

  describe "#prompt_size" do
    it "gives the estimated tokens and the real window, with context.status off too" do
      ENV["SAMAGOTCHI_CONTEXT_STATUS"] = "false"
      expect(described_class.new.prompt_size(2_000, window: window, image_tokens: 100)).to eq([600, 1_000])
    end

    it "gives no window for chi's own guess or none at all, and the server's own when it counts one" do
      guess = Samagotchi::ContextWindow::Resolved.new(tokens: 1_000, source: :default)
      tracker = described_class.new
      expect([guess, nil].map { |unknown| tracker.prompt_size(2_000, window: unknown) }).to eq([[500, nil], [500, nil]])

      tracker.capture({ "usage" => { "prompt_tokens" => 300 }, "n_ctx" => 8_000 })
      tracker.generation_done(tracker.server_usage, prompt_chars: 2_000, image_tokens: 0, window: guess)
      expect(tracker.prompt_size(2_400, window: guess)).to eq([400, 8_000])
    end
  end
end
