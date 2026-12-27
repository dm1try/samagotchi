# frozen_string_literal: true

require "spec_helper"
require "samagotchi/this_chi"

RSpec.describe Samagotchi::ThisChi do
  describe ".install_step" do
    it "is this Ruby's own gem command, quoted for a shell when its path has a space" do
      expect(described_class.install_step).to eq("#{File.join(RbConfig::CONFIG["bindir"], "gem")} install samagotchi")
      allow(Samagotchi::ChiHome).to receive(:gem_bin).with(nil).and_return("/my rubies/bin/gem")
      expect(described_class.install_step).to eq("/my\\ rubies/bin/gem install samagotchi")
    end
  end

  describe ".update_step" do
    let(:gem_spec) { Gem::Specification.new("samagotchi", "1.2.3") }

    def home(ruby: RbConfig.ruby, gem_home: Gem.dir)
      Samagotchi::ChiHome::Record.new(ruby: ruby, gem_home: gem_home, gem_path: gem_home, mise: nil,
                                      set_at: "2026-10-29T00:00:00Z", set_by_version: "1.2.3")
    end

    it "is git pull for a checkout" do
      expect(described_class.update_step(gem_spec: nil))
        .to eq("git pull in #{Samagotchi::Paths.tilde(Samagotchi::InstalledGem::ROOT)}")
    end

    it "is chi update with no chi home, or running on it" do
      expect(described_class.update_step(gem_spec: gem_spec, home: nil)).to eq("chi update")
      expect(described_class.update_step(gem_spec: gem_spec, home: home)).to eq("chi update")
    end

    it "is this Ruby's own gem install when the chi home is another chi" do
      own_gem = File.join(RbConfig::CONFIG["bindir"], "gem")
      expect(described_class.update_step(gem_spec: gem_spec, home: home(ruby: "/x/bin/ruby")))
        .to eq("chi update updates the chi home (/x/bin/ruby), not this chi, so run #{own_gem} install samagotchi")
      expect(described_class.update_step(gem_spec: gem_spec, home: home(gem_home: "/x/gems"))).to include("so run #{own_gem} install")
    end
  end
end
