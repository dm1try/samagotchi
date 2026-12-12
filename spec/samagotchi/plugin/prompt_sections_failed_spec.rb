# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin/prompt_sections"

# Plan K1b: a section's later failure calls PromptSections' failed:
# callable (the Engine marks the version and tells, as a hook's failure).
RSpec.describe Samagotchi::Plugin::PromptSections, "failed:" do
  subject(:sections) { described_class.new(failed: failed) }

  let(:calls) { [] }
  let(:failed) { ->(*args) { calls << args } }

  before { allow(Samagotchi::Log).to receive(:warn) }

  it "gets (bundle, name, version, problem) once for a section, session and problem; not for a success" do
    raising = false
    sections.add(bundle: "probe", name: "teach", context: nil, version: "abc123") { raising ? raise("boom") : "TEXT" }
    sections.add(bundle: "probe", name: "fine", context: nil, version: "abc123") { "OK" }

    sections.render("s1")
    expect(calls).to be_empty

    raising = true
    3.times { sections.render("s1") }
    expect(calls).to eq([%w[probe teach abc123] + ["RuntimeError: boom"]])
    expect(sections.render("s1").map(&:text)).to eq(%w[OK TEXT])
  end

  it "passes a nil version for a section added without one, and a value problem's words" do
    sections.add(bundle: "probe", name: "teach", context: nil) { 42 }
    sections.render("s1")
    expect(calls).to eq([["probe", "teach", nil, "returned Integer, not a String or nil"]])
  end

  it "carries a swapped-in section's version" do
    sections.swap_bundle("probe", [{ name: "teach", block: ->(_) { raise "later" }, context: nil, seed: "SEED", version: "def456" }])
    expect(sections.render("s1").map(&:text)).to eq(["SEED"])
    expect(calls).to eq([%w[probe teach def456] + ["RuntimeError: later"]])
  end

  it "is not called for a section a swap took out during the build, which only warns" do
    sections.add(bundle: "probe", name: "teach", context: nil, version: "old") do
      sections.swap_bundle("probe", [])
      raise "gone"
    end
    sections.render("s1")
    expect(calls).to be_empty
    expect(Samagotchi::Log).to have_received(:warn).with(:plugins, "prompt_section_failed", hash_including(section: "teach"))
  end

  it "is called with the lock free: a callable that peeks returns" do
    peeked = nil
    reader = described_class.new(failed: ->(bundle, *) { peeked = reader.peek(bundle) })
    reader.add(bundle: "probe", name: "teach", context: nil, version: "v") { raise "boom" }
    reader.render("s1")
    expect(peeked["teach"]).to be_a(described_class::Problem)
  end

  [["a raising block", -> { raise "boom" }], ["a value problem", -> { 42 }]].each do |what, body|
    it "goes on with the build when the callable raises, for #{what}: logged once, the build's other sections kept" do
      broken = described_class.new(failed: ->(*) { raise ArgumentError, "tell broke" })
      broken.add(bundle: "probe", name: "teach", context: nil, version: "v") { body.call }
      broken.add(bundle: "zed", name: "other", context: nil) { "OTHER" }

      expect(broken.render("s1").map(&:text)).to eq(["OTHER"])
      expect(Samagotchi::Log).to have_received(:warn)
        .with(:plugins, "prompt_section_failed_tell_failed", hash_including(error: "ArgumentError: tell broke")).once
      expect(Samagotchi::Log).to have_received(:warn).with(:plugins, "prompt_section_failed", anything).once
    end
  end

  it "needs no callable" do
    plain = described_class.new
    plain.add(bundle: "probe", name: "teach", context: nil) { raise "boom" }
    expect(plain.render("s1")).to eq([])
  end
end
