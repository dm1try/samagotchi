# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin/loader"
require "samagotchi/tools/registry"

# chi.tool(privilege: "<bundle>.<action>"): a bundle privilege that keeps
# its tool for the owner on a participant's pair turn (the registry entry's
# participant: is :deny, which Guardrails::PairBoundary refuses —
# spec/guardrails/pair_boundary_spec.rb). A tool's privilege must name this
# bundle's own action (ToolSpec.build checks the shape; the prefix is checked
# here, since it doesn't know the bundle's name). The participant: :deny it
# replaced is gone: a load error naming privilege:.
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

  it "leaves a tool without one :allow" do
    api.tool("plain", "plain") { "ok" }
    api.commit!
    expect(tools["plain"].participant).to eq(:allow)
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

  # participant: :deny went (deprecated in 0.204.0): a plugin still
  # passing it fails to load, by chi.tool and replace_tools alike, so its
  # tool is never one a participant's turn may call.
  it "refuses the old participant: keyword, by chi.tool and replace_tools alike" do
    gone = /\Atool a: participant: is gone; declare privilege:/
    expect { api.tool("a", "a", participant: :deny) { "ok" } }.to raise_error(ArgumentError, gone)
    expect(tools["a"]).to be_nil

    staged = []
    staging = Samagotchi::Plugin::Registries.new(tools: tools, stage_tools: ->(_bundle, specs, _context) { staged.concat(specs) })
    loader = described_class.new(bundle: "notes", label: "plugin.rb (bundle notes)", registries: staging)
    loader.tool("t", "t") { "ok" }
    loader.commit!
    expect { loader.replace_tools { |set| set.tool("a", "a", participant: :deny) { "ok" } } }.to raise_error(ArgumentError, gone)
    expect(staged).to be_empty
  end
end
