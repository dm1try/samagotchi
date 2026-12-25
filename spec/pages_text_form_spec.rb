# frozen_string_literal: true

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
  end
end
