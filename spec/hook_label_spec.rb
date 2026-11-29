# frozen_string_literal: true

require "samagotchi/hook_label"

RSpec.describe Samagotchi::HookLabel do
  describe ".source" do
    it "is the bundle of a bundle hook's label" do
      expect(described_class.source("guard.rb (bundle cost-cap)")).to eq("cost-cap")
    end

    it "is the label itself for any other hook" do
      expect(described_class.source("my_hook.rb")).to eq("my_hook.rb")
    end

    it "is the whole label when the bundle part isn't at its end" do
      expect(described_class.source("a (bundle x) b")).to eq("a (bundle x) b")
    end

    it "is a String for a label that isn't one" do
      expect(described_class.source(:steer)).to eq("steer")
      expect(described_class.source(nil)).to eq("")
    end
  end
end
