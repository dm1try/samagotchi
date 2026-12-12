# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin/prompt_sections"
require "samagotchi/plugin/reload"

# Plan K1: what a reload reads and switches in Plugin::PromptSections:
# .strict and #peek (writing nothing), #swap_bundle and #restore_bundle,
# a section's seed and the "still registered" rule of a build.
RSpec.describe Samagotchi::Plugin::PromptSections do
  subject(:sections) { described_class.new }

  def texts(session = "s1") = sections.render(session).to_h { |built| ["#{built.bundle}/#{built.name}", built.text] }

  def entry(name, seed: nil, &block) = { name: name, block: block, context: :ctx, seed: seed }

  def last_good = sections.instance_variable_get(:@last_good)

  def warned = sections.instance_variable_get(:@warned)

  describe ".strict" do
    it "gives the stripped text, and nil for nil or blank" do
      expect(described_class.strict(->(_) { "  hi \n" }, nil)).to eq("hi")
      expect(described_class.strict(->(_) {}, nil)).to be_nil
      expect(described_class.strict(->(_) { " \n" }, nil)).to be_nil
    end

    it "gives the block its context" do
      expect(described_class.strict(->(ctx) { "for #{ctx}" }, :me)).to eq("for me")
    end

    it "turns each problem into a Problem: a raise, a ScriptError, an exit, a non-String, an over-long text" do
      problems = [
        ->(_) { raise "boom" },
        ->(_) { raise NotImplementedError, "nope" },
        ->(_) { exit 3 },
        ->(_) { 42 },
        ->(_) { "x" * (described_class::MAX + 1) }
      ].map { |block| described_class.strict(block, nil) }
      expect(problems).to all(be_a(described_class::Problem))
      expect(problems.map(&:to_s)).to eq(["RuntimeError: boom", "NotImplementedError: nope", "SystemExit: exit",
                                          "returned Integer, not a String or nil", "is over #{described_class::MAX} characters"])
    end

    it "lets a SignalException through" do
      expect { described_class.strict(->(_) { raise Interrupt }, nil) }.to raise_error(Interrupt)
    end
  end

  describe "#peek" do
    it "reads one bundle's running sections and writes nothing: no last good text, no warn" do
      sections.add(bundle: "a", name: "one", context: nil) { "A1" }
      sections.add(bundle: "a", name: "two", context: nil) { raise "bad" }
      sections.add(bundle: "b", name: "one", context: nil) { raise "never read" }
      allow(Samagotchi::Log).to receive(:warn)

      peeked = sections.peek("a")
      expect(peeked.keys).to eq(%w[one two])
      expect(peeked["one"]).to eq("A1")
      expect(peeked["two"]).to be_a(described_class::Problem)
      expect(last_good).to be_empty
      expect(warned).to be_empty
      expect(Samagotchi::Log).not_to have_received(:warn)
    end
  end

  describe "#peek of a block that gives nothing now" do
    it "counts the text the last build kept, else the seed, writing nothing; a Problem stays one" do
      value = "BUILT"
      sections.add(bundle: "a", name: "x", context: nil) { value }
      texts
      value = nil
      expect(sections.peek("a")).to eq("x" => "BUILT")
      expect(last_good.values).to eq(["BUILT"])

      sections.swap_bundle("a", [entry("x", seed: "SEED") {}, entry("y") { raise "bad" }])
      peeked = sections.peek("a")
      expect(peeked["x"]).to eq("SEED")
      expect(peeked["y"]).to be_a(described_class::Problem)
      expect(last_good).to be_empty
    end

    it "keeps a built 'no section' as none" do
      sections.add(bundle: "a", name: "x", context: nil) {}
      texts
      expect(sections.peek("a")).to eq("x" => nil)
    end
  end

  describe "a build whose block raises a ScriptError" do
    it "keeps the last good text, as for any raise, and lets a SignalException through" do
      error = nil
      sections.add(bundle: "a", name: "x", context: nil) { error ? raise(error) : "GOOD" }
      texts
      allow(Samagotchi::Log).to receive(:warn)
      error = NotImplementedError.new("later")
      expect(texts).to eq("a/x" => "GOOD")
      error = Interrupt.new
      expect { texts }.to raise_error(Interrupt)
    end
  end

  describe "#swap_bundle and #restore_bundle" do
    it "swaps one bundle's sections in prompt order and leaves the others" do
      sections.add(bundle: "a", name: "x", context: nil) { "A-old" }
      sections.add(bundle: "c", name: "x", context: nil) { "C" }
      sections.swap_bundle("a", [entry("z") { "A-z" }, entry("b") { |ctx| "A-b #{ctx}" }])
      expect(texts.keys).to eq(%w[a/b a/z c/x])
      expect(texts["a/b"]).to eq("A-b ctx")
    end

    it "is undone whole: the sections, their last good texts and warn marks as they were" do
      text = "good"
      sections.add(bundle: "a", name: "x", context: nil) { text }
      sections.add(bundle: "c", name: "x", context: nil) { "C" }
      texts
      allow(Samagotchi::Log).to receive(:warn)
      text = 7
      texts
      before = [last_good.dup, warned.dup]

      old = sections.swap_bundle("a", [entry("y") { "new" }])
      expect(last_good.keys.map { |key| key[1] }).to eq(%w[c])
      expect(warned).to be_empty
      sections.restore_bundle("a", old)

      expect([last_good, warned]).to eq(before)
      expect(texts).to eq("a/x" => "good", "c/x" => "C")
    end

    it "never shows the old version's text when a new section fails: its seed, else nothing (K0's case)" do
      sections.add(bundle: "a", name: "x", context: nil) { "OLD" }
      texts
      sections.swap_bundle("a", [entry("x", seed: "SEED") { raise "boom" }])
      allow(Samagotchi::Log).to receive(:warn)
      expect(texts).to eq("a/x" => "SEED")

      sections.swap_bundle("a", [entry("x") { raise "boom" }])
      expect(texts).to eq({})
    end

    it "prefers a last good text over the seed, and a last good 'no section' too" do
      value = "LIVE"
      sections.swap_bundle("a", [entry("x", seed: "SEED") { value.is_a?(Exception) ? raise(value) : value }])
      allow(Samagotchi::Log).to receive(:warn)
      texts
      value = RuntimeError.new("later")
      expect(texts).to eq("a/x" => "LIVE")

      value = nil
      texts
      value = RuntimeError.new("again")
      expect(texts).to eq({})
    end

    it "warns again for a new version's section that fails as the old one did" do
      sections.add(bundle: "a", name: "x", context: nil) { raise "boom" }
      allow(Samagotchi::Log).to receive(:warn)
      texts
      sections.swap_bundle("a", [entry("x") { raise "boom" }])
      texts
      expect(Samagotchi::Log).to have_received(:warn).with(:plugins, "prompt_section_failed", anything).twice
    end
  end

  describe "a build in flight across a swap" do
    it "writes no last good text, and no warn mark, for a section swapped out while its block ran" do
      swap = -> { sections.swap_bundle("a", [entry("x", seed: "NEW") { raise "new fails" }]) }
      sections.add(bundle: "a", name: "x", context: nil) do
        swap.call
        "OLD IN FLIGHT"
      end
      expect(texts).to eq("a/x" => "OLD IN FLIGHT")
      expect(last_good).to be_empty

      allow(Samagotchi::Log).to receive(:warn)
      expect(texts).to eq("a/x" => "NEW")
    end
  end
end

RSpec.describe Samagotchi::Plugin::Reload::PromptChange, ".between" do
  def size(name, before, after) = Samagotchi::Plugin::Reload::SectionSize.new(name: name, before: before, after: after)

  it "is nil for equal texts, nil and a missing section being the same" do
    expect(described_class.between({ "a" => "x", "b" => nil }, { "a" => "x", "c" => nil })).to be_nil
    expect(described_class.between({}, {})).to be_nil
  end

  it "names what was added, dropped and changed, with sizes in characters" do
    change = described_class.between({ "a" => "x", "b" => "yy", "c" => "zzz" }, { "a" => "x", "b" => "yyy", "d" => "dddd" })
    expect(change.added).to eq([size("d", nil, 4)])
    expect(change.dropped).to eq([size("c", 3, nil)])
    expect(change.changed).to eq([size("b", 2, 3)])
  end

  it "counts a running block that does not read as a change, its size unknown" do
    problem = Samagotchi::Plugin::PromptSections::Problem.new(message: "boom")
    expect(described_class.between({ "a" => problem }, { "a" => "x" }).changed).to eq([size("a", nil, 1)])
    expect(described_class.between({ "a" => problem }, {}).dropped).to eq([size("a", nil, nil)])
  end
end
