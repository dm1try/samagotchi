# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"
require "samagotchi/engine"
require "samagotchi/edits_command"
require "samagotchi/session"
require_relative "support/cut_lanes"

# chi's own cut in whole turns of a real Engine, on each loop, against a
# host that refuses a request over its window (CutLanes).
RSpec.describe "chi's own cut in a turn" do
  let(:dir) { File.realpath(Dir.mktmpdir("chi-cut-turn")) }
  let(:window) { 60_000 }
  let(:cut) { "window" }
  let(:events) { [] }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: lane.model, working_directory: dir) }

  around do |example|
    FakeProviderServer.without_webmock { with_env("SAMAGOTCHI_LLM_CONTEXT_CUT" => cut) { Dir.chdir(dir) { example.run } } }
  end

  before { allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("") }

  after do
    lane.stop
    FileUtils.remove_entry(dir)
  end

  # Reads of cart_1.rb, cart_2.rb…, each about 1,400 tokens; every fourth
  # step a command that prints as much.
  def reading(count, from: 1)
    (from...(from + count)).map do |n|
      File.write(File.join(dir, "cart_#{n}.rb"), (1..100).map { |line| "item_#{n}_#{line} = price(#{line}) # a line of the cart" }.join("\n"))
      (n % 4).zero? ? { id: "call_#{n}", run: "cat cart_#{n}.rb" } : { id: "call_#{n}", read: "cart_#{n}.rb" }
    end
  end

  def turn(prompt, steps)
    engine.session = session
    lane.steps.replace([*steps, "Done."])
    engine.run_turn(session, prompt, on_event: ->(event) { events << event })
  end

  def rows = events.select { |event| event[:type] == :llm_context_edited }
  def retries = events.count { |event| event[:type] == :generation_retrying }
  def pointers(text) = lane.texts(text).grep(/(removed|shortened) by chi to save space/)

  shared_examples "a turn longer than the window" do
    let(:engine) { lane.engine(**(known ? { window_tokens: window } : {})) }
    let(:lane) { lane_class.new(window) }
    let(:known) { true }

    it "ends, with no refusal, when the window is known: the old outputs went as pointers" do
      result = turn("read the carts", reading(60))

      expect(result.output).to eq("Done.")
      expect(lane.refused).to be_empty
      expect(lane.sizes.max).to be_between(40_000, window)
      expect(rows.size).to be_between(1, 6)
      expect(rows.map { |row| row[:text] }).to all(match(/\A✂ chi shortened \d+ old outputs · frees ~[\d.]+k tokens \(the context window was full\)\z/))
      expect(retries).to eq(0)
      calls, outputs = lane.pairs(lane.requests.last)
      expect(outputs).to eq(calls)
      expect(lane.texts(lane.requests.last).join).to include("read the carts", "[CONTEXT: chi removed the text of ")
    end

    context "with the cut off" do
      let(:cut) { "off" }

      it "fails as before: one refused request, no retry, no edit" do
        expect { turn("read the carts", reading(60)) }.to raise_error(Samagotchi::LLM::BadRequest)
        expect([lane.refused.size, rows, retries]).to eq([1, [], 0])
        expect(session.messages.none? { |entry| entry.key?(:edits) }).to be(true)
      end
    end

    context "when the window isn't known" do
      let(:known) { false }

      it "ends: one refusal and one retry for each cut" do
        expect(turn("read the carts", reading(60)).output).to eq("Done.")
        expect(rows.size).to be_between(1, 6)
        expect([lane.refused.size, retries]).to eq([rows.size, rows.size])
        expect(rows.map { |row| row[:why] }.uniq).to eq(["overflow"])
      end
    end

    it "sends the same bytes after a save and a load, and every pointer's file holds the text" do
      turn("read the carts", reading(45))
      session.save
      loaded = Samagotchi::Session.load(session.id)
      lane.steps.replace(["Done again."])
      engine.run_turn(loaded, "thanks")

      before, after = lane.requests.last(2).map { |text| lane.texts(text) }
      expect(after.first(before.size)).to eq(before)
      paths = pointers(lane.requests.last).filter_map { |text| text[%r{Read (/\S+\.txt) before}, 1] }
      expect(paths).not_to be_empty
      saved = paths.map { |path| File.read(path) }
      expect(saved).to all(match(/item_\d+_1 = price.*item_\d+_100 = price/m))
      expect(paths).to all(start_with(File.join(Samagotchi::Session.session_dir(session.id), "tool_output", "cut")))
    end

    describe "the session's own budget" do
      def budget(tokens, cut: :budget) = session.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: tokens, cut: cut)

      it "is where it cuts under cut: budget, a fifth of it at least each time" do
        budget(30_000)
        expect(turn("read the carts", reading(60)).output).to eq("Done.")

        expect(rows.size).to be >= 2
        expect(rows.map { |row| row[:text] }).to all(end_with("(the budget of 30k was reached)"))
        expect(rows.map { |row| row[:freed_tokens] }).to all(be >= 6000)
        expect(lane.sizes.max).to be_between(25_000, 33_000)
      end

      it "only warns under cut: window" do
        budget(30_000, cut: :window)
        turn("read the carts", reading(25))

        expect(rows).to be_empty
        expect(lane.sizes.max).to be > 33_000
        expect(lane.texts(lane.requests.last).join).to match(/\[CONTEXT: [^\]]*30/)
      end

      it "over the window, it cuts at the window" do
        budget(90_000)
        expect(turn("read the carts", reading(45)).output).to eq("Done.")

        expect(lane.refused).to be_empty
        expect(rows.map { |row| row[:why] }.uniq).to eq(["window"])
      end

      it "turned on over it already, cuts once, at the next turn's first request" do
        turn("read the carts", reading(25))
        expect(rows).to be_empty
        budget(20_000)
        turn("thanks", [])

        expect(rows.size).to eq(1)
        expect(pointers(lane.requests.last)).not_to be_empty
      end

      it "cuts the same outputs to the same pointers again after /edits restore" do
        turn("read the carts", reading(25))
        budget(20_000)
        turn("thanks", [])
        first = pointers(lane.requests.last)
        edit = Samagotchi::LLMContextBatch.list(session.messages, strategy: nil).turns.flat_map(&:edits).find { |found| found.by == "chi" }
        request = Samagotchi::EditsCommand.line_request("restore", edit.id)
        Samagotchi::EditsCommand.apply(session.messages, request, strategy: nil)
        budget(nil, cut: :window)
        turn("once more", [])
        expect(pointers(lane.requests.last)).to be_empty

        budget(20_000)
        turn("and again", [])
        expect(pointers(lane.requests.last)).to eq(first)
      end
    end

    context "when the context is mostly the model's own text" do
      let(:thoughts) { (100..130).map { |n| { id: "call_#{n}", run: "true", say: "I think about item #{n}. " * 400 } } }

      # What the worker does around a turn that fails (TurnFlow): the
      # checkpoint shares its entries with the turn.
      def failed_turn
        checkpoint = engine.messages_checkpoint
        before = Marshal.dump(session.messages)
        expect { turn("think", thoughts) }.to raise_error(Samagotchi::LLM::BadRequest)
        engine.rollback_to(checkpoint)
        expect(Marshal.dump(session.messages)).to eq(before)
      end

      it "fails as before, and the session goes back to what it was, a cut of an older turn's outputs with it" do
        turn("read the carts", reading(20))
        events.clear
        failed_turn
        expect(rows.map { |row| row[:why] }).to eq(%w[window overflow])
        expect(session.messages.none? { |entry| entry.key?(:edits) }).to be(true)
        expect(turn("thanks", []).output).to eq("Done.")
        expect(pointers(lane.requests.last)).to be_empty
      end
    end
  end

  CutLanes::ALL.each do |name, lane_class|
    describe "on #{name}" do
      let(:lane_class) { lane_class }

      it_behaves_like "a turn longer than the window"
    end
  end
end
