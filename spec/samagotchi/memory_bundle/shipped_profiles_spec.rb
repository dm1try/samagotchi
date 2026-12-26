# frozen_string_literal: true

require "spec_helper"
require "samagotchi/bundle_manifest"
require "samagotchi/memory_bundle/source"
require "samagotchi/memory_bundle/system_bundle"

# The profiles chi ships (lib/samagotchi/bundles/core and dev): meta
# bundles whose manifest names members in includes: (docs/memory.md).
RSpec.describe "The shipped bundle profiles" do
  shipped_dir = Samagotchi::MemoryBundle::SourceNormalizer::SHIPPED_DIR
  manifests = Dir.children(shipped_dir).sort.filter_map do |dir|
    path = File.join(shipped_dir, dir)
    next unless File.file?(File.join(path, "manifest.yml"))

    [dir, Samagotchi::BundleManifest.read(dir: path)]
  end.to_h
  metas = manifests.select { |_, m| m.meta? }
  plain = manifests.reject { |_, m| m.meta? || m.name == Samagotchi::MemoryBundle::SystemBundle::BUNDLE_NAME }

  it "ships core and dev" do
    expect(metas.keys).to eq(%w[core dev])
    expect(metas.transform_values(&:name)).to eq("core" => "core", "dev" => "dev")
  end

  it "core is the safety set" do
    expect(metas["core"].includes).to eq(%w[loop-guard guardrails slow-commands agents-md cost-cap work-cap])
  end

  # Bundles no profile installs: check-in is opt-in (off by default); web-search needs a service the user runs
  # (a SearXNG), they are a page the user opts into (schedules, reflect), or they open the owner's
  # sessions to other people (participants: sharing is the owner's choice), or pair with Vibe on request;
  # memory-history is new and tried by hand first.
  in_no_profile = %w[check-in memory-history participants reflect schedules vibe-peer web-search]

  it "puts every shipped bundle but the system bundle, the profiles and the ones in no profile in exactly one profile" do
    members = metas.values.flat_map(&:includes)
    expect(members.tally.select { |_, n| n > 1 }).to eq({})
    expect(members.sort).to eq((plain.keys - in_no_profile).sort)
    expect(plain.keys & in_no_profile).to eq(in_no_profile)
  end

  it "names only shipped bundles that aren't metas, by the name their manifest gives" do
    metas.each_value do |meta|
      meta.includes.each do |member|
        expect(plain).to have_key(member), "#{meta.name} includes #{member}, which chi doesn't ship as a plain bundle"
        expect(plain[member].name).to eq(member)
      end
    end
  end

  it "keeps a profile's dir to its manifest.yml: no files or plugin" do
    metas.each do |dir, meta|
      expect(Dir.children(File.join(shipped_dir, dir))).to eq(["manifest.yml"])
      expect([meta.files, meta.plugin]).to eq([{}, nil])
      expect(meta.scope).to eq("system")
    end
  end
end
