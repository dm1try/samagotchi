# frozen_string_literal: true

require "spec_helper"
require "samagotchi/testing"

# ctx.chips (docs/plugins.md, Chips): a bundle's own chips, checked, kept per
# bundle; in the test kit in memory, so nothing is written to the state dir.
RSpec.describe "ctx.chips" do
  let(:recorder) { Samagotchi::Testing::Recorder.new }
  let(:host) { Samagotchi::Testing::Host.build(recorder) }
  let(:ctx) { Samagotchi::Plugin::Context.new(bundle: "cost-cap", label: "l", settings: {}, host: host) }
  let(:other) { Samagotchi::Plugin::Context.new(bundle: "other", label: "l", settings: {}, host: host) }

  it "sets a chip with what the web draws, and lists it" do
    expect(ctx.chips.set("cap", label: "cap · $4.10 of $5.00", state: :warn, title: "cost-cap: 82%",
                                body: "Used **$4.10**.", at: Time.utc(2026, 11, 30, 12, 0, 0),
                                actions: [{ label: "Raise to $10", command: "/cap 10", primary: true },
                                          { label: "Docs", url: "https://example.com/cap" }])).to be true

    chip = ctx.chips.list["cap"]
    expect(chip).to include(label: "cap · $4.10 of $5.00", state: "warn", dot: false, title: "cost-cap: 82%",
                            body: "Used **$4.10**.", at: "2026-11-30T12:00:00Z")
    expect(chip[:actions]).to eq([{ "label" => "Raise to $10", "command" => "/cap 10", "primary" => true },
                                  { "label" => "Docs", "url" => "https://example.com/cap" }])
    expect(chip[:set_at]).to be_a(String)
  end

  it "writes nothing for the same chip again, once per change" do
    3.times { ctx.chips.set("cap", label: "cap · $1.00 of $5.00") }
    expect(recorder.chips.writes).to eq(1)
    expect(ctx.chips.set("cap", label: "cap · $1.00 of $5.00")).to be false
    ctx.chips.set("cap", label: "cap · $1.10 of $5.00")
    expect(recorder.chips.writes).to eq(2)
  end

  it "removes a chip, true when there was one" do
    ctx.chips.set("cap", label: "cap")
    expect(ctx.chips.remove("cap")).to be true
    expect(ctx.chips.remove("cap")).to be false
    expect(ctx.chips.list).to eq({})
    expect(recorder.chips.writes).to eq(2)
  end

  it "keeps each bundle to its own chips" do
    ctx.chips.set("cap", label: "mine")
    other.chips.set("cap", label: "theirs")
    other.chips.remove("x")

    expect(ctx.chips.list["cap"][:label]).to eq("mine")
    expect(other.chips.list["cap"][:label]).to eq("theirs")
    expect(recorder.chips.all.keys).to contain_exactly("cost-cap", "other")
  end

  it "takes at most 3 chips a bundle; a 4th raises, a change to one of the 3 doesn't" do
    %w[a b c].each { |name| ctx.chips.set(name, label: name) }
    expect { ctx.chips.set("d", label: "d") }.to raise_error(ArgumentError, /at most 3 chips/)
    expect(ctx.chips.set("a", label: "a2")).to be true
    expect(other.chips.set("d", label: "d")).to be true
  end

  it "cuts a label to one line of 40 characters" do
    ctx.chips.set("cap", label: "line\none #{"x" * 60}")
    expect(ctx.chips.list["cap"][:label]).to eq("line one #{"x" * 31}")
  end

  it "refuses a bad name, label, state, dot, time or action, and more than 4 actions" do
    expect { ctx.chips.set("Cap!", label: "x") }.to raise_error(ArgumentError, /name/)
    expect { ctx.chips.set("cap", label: "  ") }.to raise_error(ArgumentError, "a chip needs a label")
    expect { ctx.chips.set("cap", label: "x", state: :red) }.to raise_error(ArgumentError, /state is one of ok, warn, error/)
    expect { ctx.chips.set("cap", label: "x", dot: "yes") }.to raise_error(ArgumentError, /dot/)
    expect { ctx.chips.set("cap", label: "x", at: "yesterday") }.to raise_error(ArgumentError, /at:/)
    expect { ctx.chips.set("cap", label: "x", actions: [{ label: "x" }]) }.to raise_error(ArgumentError, "a card action needs a command")
    expect { ctx.chips.set("cap", label: "x", actions: [{ label: "x", url: "javascript:1" }]) }
      .to raise_error(ArgumentError, /http\(s\)/)
    five = Array.new(5) { |i| { label: "b#{i}", command: "/b #{i}" } }
    expect { ctx.chips.set("cap", label: "x", actions: five) }.to raise_error(ArgumentError, "a chip has at most 4 actions")
    expect(recorder.chips.writes).to eq(0)
  end

  it "does nothing with no session yet" do
    recorder.set(session_id: nil)
    expect(ctx.chips.set("cap", label: "x")).to be false
    expect(ctx.chips.remove("cap")).to be false
    expect(ctx.chips.list).to eq({})
  end
end
