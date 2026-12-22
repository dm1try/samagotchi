# frozen_string_literal: true

require "spec_helper"
require "samagotchi/vision_context"
require "samagotchi/vision_support"

RSpec.describe Samagotchi::ImagePlan do
  describe ".dropped_count" do
    it "drops nothing up to the limit, then the oldest in steps of limit/2" do
      expect((18..41).map { |total| described_class.dropped_count(total, 20) })
        .to eq([0, 0, 0] + ([10] * 10) + ([20] * 10) + [30])
    end

    it "steps by one image when the limit is 1" do
      expect((1..4).map { |total| described_class.dropped_count(total, 1) }).to eq([0, 1, 2, 3])
    end

    it "always sends between limit - step + 1 and limit images" do
      (1..9).each do |limit|
        ((limit + 1)..60).each do |total|
          sent = total - described_class.dropped_count(total, limit)
          expect(sent).to be_between(limit - [limit / 2, 1].max + 1, limit)
        end
      end
    end
  end

  describe ".sent_tokens" do
    let(:entries) { [{ role: "user", content: "x", images: [{ width: 280, height: 280 }] }, { role: "model", content: "ok" }] }

    def vision(value) = Samagotchi::VisionContext.new(capability: Samagotchi::VisionSupport::Answer.new(value: value, reason: nil))

    it "counts the entries' images, and 0 when the model can't see images or no session holds them" do
      expect(described_class.sent_tokens(entries, vision(true))).to eq(100)
      expect(described_class.sent_tokens(entries, Samagotchi::VisionContext.new)).to eq(100)
      expect(described_class.sent_tokens(entries, vision(false))).to eq(0)
      expect(described_class.sent_tokens(entries, nil)).to eq(0)
    end

    it "asks what the model can see only when there are images" do
      asked = Samagotchi::VisionContext.new(capability: -> { raise "asked" })

      expect(described_class.sent_tokens([{ role: "user", content: "x" }], asked)).to eq(0)
    end
  end
end
