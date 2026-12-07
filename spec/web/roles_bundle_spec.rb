# frozen_string_literal: true

require "spec_helper"
require "samagotchi/web/roles"
require "samagotchi/bundle_manifest"

# Web::Roles::BUNDLE names bundle privileges a non-owner role holds. A typo
# there grants nothing (it fails closed), so this pins each name to the
# shipped bundle that declares it: its prefix is a shipped bundle's name, and
# that bundle's manifest (a panel's visible_to:) or plugin (a tool's
# privilege:) names it.
RSpec.describe "Web::Roles::BUNDLE names" do
  shipped = File.expand_path("../../lib/samagotchi/bundles", __dir__)
  names = Samagotchi::Web::Roles::BUNDLE.values.flatten.uniq

  it "lists at least one name" do
    expect(names).not_to be_empty
  end

  names.each do |name|
    it "#{name}: a shipped bundle's, which declares it" do
      bundle = name.split(".", 2).first
      dir = File.join(shipped, bundle)
      expect(File.directory?(dir)).to be(true), "#{name}: no shipped bundle #{bundle}"

      manifest = Samagotchi::BundleManifest.new(path: File.join(dir, "manifest.yml"))
      in_panels = manifest.panels.any? { |panel| panel.visible_to == name }
      plugin = File.join(dir, "plugin.rb")
      in_tools = File.exist?(plugin) && File.read(plugin).include?(%(privilege: "#{name}"))
      expect(in_panels || in_tools).to be(true), "#{name}: #{bundle} declares no panel or tool with it"
    end
  end
end
