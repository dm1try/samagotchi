# frozen_string_literal: true

require "spec_helper"
require "samagotchi/toolkit"
require "samagotchi/plugin/api"
require "samagotchi/plugin/loader"

RSpec.describe Samagotchi::Toolkit::PluginKits do
  def kit(name, source)
    Samagotchi::Toolkit::Kit.new(name: name, base: "lean", source: source)
  end

  it "reads a frozen snapshot and swaps one bundle's kits" do
    registry = described_class.new([kit("old", "bundle"), kit("other", "other")])

    snapshot = registry.to_a
    expect(snapshot).to be_frozen
    expect(registry.swap_bundle("bundle", [kit("new", "bundle")])).to eq(snapshot)
    expect(registry.to_a.map(&:name)).to eq(%w[other new])

    registry.restore_bundle("bundle", snapshot)
    expect(registry.to_a.map(&:name)).to eq(%w[old other])
  end

  it "appends kits and restores the complete old snapshot" do
    registry = described_class.new
    registry.concat([kit("one", "bundle")])
    expect(registry.find { |item| item.name == "one" }.source).to eq("bundle")
    old = registry.swap_bundle("bundle", [kit("two", "bundle")])

    expect(old.map(&:name)).to eq(["one"])
    expect(registry.to_a.map(&:name)).to eq(["two"])
    registry.restore_bundle("bundle", old)
    expect(registry.to_a.map(&:name)).to eq(["one"])
  end

  it "Api#commit! still appends kits to PluginKits" do
    registry = described_class.new
    api = Samagotchi::Plugin::Api.new(
      bundle: "bundle", label: "plugin.rb (bundle bundle)",
      registries: Samagotchi::Plugin::Registries.new(toolkits: registry)
    )
    api.toolkit("coding", base: "child", prompt: "Write code")

    api.commit!

    expect(registry.to_a).to eq([kit("coding", "bundle").with(base: "child", prompt: "Write code")])
  end
end
