# frozen_string_literal: true

require "json"
require "spec_helper"
require "samagotchi/pages"

# A stored page as text (Pages::TextForm): the words `chi page` prints.
RSpec.describe Samagotchi::Pages::TextForm do
  describe ".cell" do
    it "formats money, counts and nil as the page will" do
      expect(described_class.cell(14.221, "money")).to eq("$14.2210")
      expect(described_class.cell(999, "count")).to eq("999")
      expect(described_class.cell(1234, "count")).to eq("1.2k")
      expect(described_class.cell(3_400_000, "count")).to eq("3.4M")
      expect(described_class.cell(nil, "money")).to eq("—")
      expect(described_class.cell("n/a", "money")).to eq("n/a")
    end

    # The cases chi web prints the same (spec/web/public/page_table.test.js).
    JSON.parse(File.read(File.expand_path("fixtures/page_cell_cases.json", __dir__)))["cases"].each do |example|
      it "prints #{example["value"].inspect} (#{example["format"] || "no format"}) as #{example["text"]}, as chi web does" do
        expect(described_class.cell(example["value"], example["format"])).to eq(example["text"])
      end
    end

    it "prints a negative zero as 0, and a number with no whole value as it is" do
      expect(described_class.cell(-0.0, nil)).to eq("0")
      expect(described_class.cell(-0.0, "money")).to eq("$0.0000")
      expect(described_class.cell(1234.5, nil)).to eq("1234.5")
    end
  end

  it "says a block's type is one this chi doesn't print, in the summary and in the lines" do
    block = { "type" => "list", "items" => [] }
    expect(described_class.summary(block)).to eq(["- list (this chi doesn't print it)"])
    expect(described_class.block_lines(block)).to eq(["(a list block this chi doesn't print)"])
  end
end
