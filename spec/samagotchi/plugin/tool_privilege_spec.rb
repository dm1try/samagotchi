# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin/loader"
require "samagotchi/tools/registry"

# chi.tool(privilege: "<bundle>.<action>"): a bundle privilege that keeps
# its tool for the owner on a participant's pair turn (the registry entry's
# participant: is :deny, which Guardrails::PairBoundary refuses —
# spec/guardrails/pair_boundary_spec.rb). A tool's privilege must name this
# bundle's own action (ToolSpec.build checks the shape; the prefix is checked
# here, since it doesn't know the bundle's name). participant: :deny is
# replaced by it: it loads for one release with a warning line naming the
# replacement, and goes next release (docs/plugins.md).
RSpec.describe Samagotchi::Plugin::Api, "chi.tool(privilege:)" do
  let(:tools) { Samagotchi::Tools::Registry.new }
  let(:registries) { Samagotchi::Plugin::Registries.new(tools: tools) }
  let(:api) { described_class.new(bundle: "notes", label: "plugin.rb (bundle notes)", registries: registries) }

  it "registers a tool with this bundle's privilege: the entry keeps it for the owner" do
    api.tool("catalog_add", "adds a source", privilege: "notes.manage") { "ok" }
    api.commit!
    entry = tools["catalog_add"]
    expect(entry.source).to eq("notes")
    expect(entry.participant).to eq(:deny)
  end

  it "behaves as today without one: :allow by default, :deny as declared" do
    api.tool("plain", "plain") { "ok" }
    api.tool("kept", "kept", participant: :deny) { "ok" }
    api.commit!
    expect(tools["plain"].participant).to eq(:allow)
    expect(tools["kept"].participant).to eq(:deny)
  end

  it "refuses another bundle's privilege prefix, a load error naming the bundle's own" do
    expect { api.tool("x", "x", privilege: "knowledge.manage") { "ok" } }
      .to raise_error(ArgumentError, "tool x: privilege \"knowledge.manage\" must be notes.<action>, this bundle's own")
    expect { api.tool("x", "x", privilege: "other.manage") { "ok" } }
      .to raise_error(ArgumentError, /must be notes\.<action>/)
    expect(tools["x"]).to be_nil
  end

  it "checks the set replace_tools stages too, before staging it" do
    staged = []
    staging = Samagotchi::Plugin::Registries.new(tools: tools, stage_tools: ->(_bundle, specs, _context) { staged.concat(specs) })
    loader = described_class.new(bundle: "notes", label: "plugin.rb (bundle notes)", registries: staging)
    loader.tool("t", "t") { "ok" }
    loader.commit!

    expect { loader.replace_tools { |set| set.tool("x", "x", privilege: "knowledge.manage") { "ok" } } }
      .to raise_error(ArgumentError, /must be notes\.<action>/)
    expect(staged).to be_empty

    loader.replace_tools { |set| set.tool("y", "y", privilege: "notes.manage") { "ok" } }
    expect(staged.map(&:name)).to eq(%w[y])
  end

  describe "participant: :deny (deprecated)" do
    it "loads with one warning line naming privilege:, and behaves as before" do
      allow(Samagotchi::Log).to receive(:warn).and_call_original
      api.tool("a", "a", participant: :deny) { "ok" }
      api.tool("b", "b", participant: :deny) { "ok" }
      api.commit!

      expect(Samagotchi::Log).to have_received(:warn)
        .with(:plugins, "plugin_participant_deprecated", hash_including(bundle: "notes", msg: /privilege: "notes\.<action>"/)).once
      expect(tools["a"].participant).to eq(:deny)
      expect(tools["b"].participant).to eq(:deny)
    end

    it "warns for no tool that doesn't declare it" do
      allow(Samagotchi::Log).to receive(:warn).and_call_original
      api.tool("plain", "plain") { "ok" }
      api.tool("privileged", "privileged", privilege: "notes.manage") { "ok" }
      api.commit!
      expect(Samagotchi::Log).not_to have_received(:warn).with(:plugins, "plugin_participant_deprecated", anything)
    end
  end
end
