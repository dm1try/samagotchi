# frozen_string_literal: true

require "spec_helper"
require "samagotchi/tool_found"

RSpec.describe Samagotchi::ToolFound do
  it "collects valid memory, file and URL entries and restores the previous slot" do
    expect(described_class.current).to be_nil

    found = described_class.collect do
      described_class.add(kind: "memory", name: "design")
      described_class.add(kind: "file", path: "lib/tool.rb")
      described_class.add(kind: "url", url: "https://example.test/a")
      expect(described_class.current).to be_an(Array)
    end

    expect(found).to eq([{ kind: "memory", name: "design" },
                         { kind: "file", path: "lib/tool.rb" },
                         { kind: "url", url: "https://example.test/a" }])
    expect(described_class.current).to be_nil
  end

  it "drops invalid entries and entries after the per-run limit" do
    found = described_class.collect do
      described_class.add(kind: "memory", name: "")
      described_class::MAX_ENTRIES.times { |index| described_class.add(kind: "memory", name: index.to_s) }
      described_class.add(kind: "memory", name: "extra")
    end

    expect(found.size).to eq(described_class::MAX_ENTRIES)
    expect(found.last).to eq(kind: "memory", name: "19")
  end

  it "does nothing outside a collection slot" do
    expect { described_class.add(kind: "memory", name: "design") }.not_to raise_error
    expect(described_class.current).to be_nil
  end
end
