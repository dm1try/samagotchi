# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin/api"
require "samagotchi/plugin/loader"
require "samagotchi/commands/registry"
require "samagotchi/tools/registry"
require "samagotchi/tools/tool_index"
require "samagotchi/hooks/registry"
require "samagotchi/peer_registry"
require "samagotchi/system_one/judgments"
require "samagotchi/bridge/audience_contract"
require "samagotchi/audience_roles"

# Plugin::Api#names (plan C3): what a plugin's #register staged, by name,
# the same moment as #counts; what the load record and the state's row keep.
RSpec.describe Samagotchi::Plugin::Api, "#names" do
  let(:registries) do
    Samagotchi::Plugin::Registries.new(
      commands: Samagotchi::Commands::Registry.new, tools: Samagotchi::Tools::Registry.new,
      hooks: Samagotchi::Hooks::Registry.new, services: Samagotchi::Plugin::Services.new, toolkits: [],
      tool_index: Samagotchi::Tools::ToolIndex.new, prompt_sections: Samagotchi::Plugin::PromptSections.new,
      judgments: Samagotchi::SystemOne::Judgments.new, peer_registry: Samagotchi::PeerRegistry.new,
      audiences: Samagotchi::Bridge::AudienceContract::Declared.new, init: ->(*, **) {}
    )
  end

  def api(bundle = "participants")
    described_class.new(bundle: bundle, label: "plugin.rb (bundle #{bundle})", registries: registries)
  end

  it "names each kind it staged, in strings only, a key only for a kind with entries" do
    chi = api
    chi.command("/kn", "k") { |_args, _ctx| "" }
    chi.tool("kn_search", "search", params: {}) { |_args, _ctx| "" }
    chi.tool("kn_read", "read", params: {}) { |_args, _ctx| "" }
    chi.on(:before_turn) { |_event| nil }
    chi.on("before_turn", priority: 5) { |_event| nil }
    chi.on(:after_turn) { |_event| nil }
    chi.prompt_section(:teach) { "text" }
    chi.toolkit("kn-kit", base: "full")
    chi.peer("probe")
    contract = Samagotchi::Bridge::AudienceContract
    chi.audience("participant", contract: contract::VERSION, interest: %w[generation_chunk], outputs: %w[generation_chunk],
                                projector: ->(_viewer) { Object.new }, fold: -> { Object.new })
    chi.judgment("fit", questions: { "ok" => { type: "noul", instructions: "Is it fine?" } })
    chi.service(:index) { :up }
    chi.init("indexing the repo") { "3 files" }
    chi.tool_source(call: ->(*) { "" }, acts_as: ->(*) { "" }, label: "servers")

    names = chi.names
    expect(names).to eq(commands: ["/kn"], tools: %w[kn_search kn_read], hooks: %w[before_turn after_turn],
                        prompt_sections: ["teach"], toolkits: ["kn-kit"], peers: ["probe"], audiences: ["participant"],
                        judgments: ["participants.fit"], services: ["participants:index"], inits: ["indexing the repo"],
                        tool_sources: ["servers"])
    # The hooks' count stays the handlers'.
    expect(chi.counts[:hooks]).to eq(3)
    expect(names).to be_frozen
    expect(names.values).to all(be_frozen)
    expect(names.values.flatten).to all(be_a(String).and(be_frozen))
  ensure
    registries.services.stop_all
  end

  it "has no key for a plugin that staged nothing" do
    expect(api.names).to eq({})
  end

  it "keeps at most 200 names of a kind" do
    chi = api("many")
    250.times { |n| chi.tool("many_t#{n}", "t", params: {}) { |_args, _ctx| "" } }

    expect(chi.names[:tools].size).to eq(described_class::NAMES_MAX)
    expect(chi.names[:tools].last).to eq("many_t199")
    expect(chi.counts[:tools]).to eq(250)
  end

  it "copies a name, never freezing the plugin's own string" do
    name = +"probe"
    chi = api("own")
    chi.peer(name)

    expect(chi.names[:peers]).to eq(["probe"])
    expect(name).not_to be_frozen
  end
end
