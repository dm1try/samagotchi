# frozen_string_literal: true

require "samagotchi/session_window"

RSpec.describe Samagotchi::SessionWindow do
  def configure(key, value)
    allow(Samagotchi::Config).to receive(:get).and_call_original
    allow(Samagotchi::Config).to receive(:get).with(key).and_return(value)
  end

  describe ".days" do
    it "is the requested days, capped by max, with no retention set" do
      configure("session.retention_days", nil)
      expect(described_class.days(7)).to eq(7)
      expect(described_class.days(30)).to eq(14)
      expect(described_class.days(30, max: 20)).to eq(20)
    end

    it "ignores a retention that isn't positive" do
      configure("session.retention_days", 0)
      expect(described_class.days(30)).to eq(14)
      configure("session.retention_days", -3)
      expect(described_class.days(30)).to eq(14)
    end

    it "is capped by a retention below max" do
      configure("session.retention_days", 5)
      expect(described_class.days(30)).to eq(5)
      expect(described_class.days(3)).to eq(3)
    end

    it "keeps max when the retention is above it" do
      configure("session.retention_days", 90)
      expect(described_class.days(30)).to eq(14)
    end
  end

  describe ".max_sessions" do
    it "is max with no session.max_count set" do
      configure("session.max_count", nil)
      expect(described_class.max_sessions).to eq(500)
      expect(described_class.max_sessions(max: 50)).to eq(50)
    end

    it "ignores a count that isn't positive" do
      configure("session.max_count", 0)
      expect(described_class.max_sessions).to eq(500)
      configure("session.max_count", -1)
      expect(described_class.max_sessions).to eq(500)
    end

    it "is lowered by a count below max" do
      configure("session.max_count", 120)
      expect(described_class.max_sessions).to eq(120)
    end

    it "keeps max when the count is above it" do
      configure("session.max_count", 2000)
      expect(described_class.max_sessions).to eq(500)
    end
  end
end
