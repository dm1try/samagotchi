# frozen_string_literal: true

require "spec_helper"
require "json"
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

  it "keeps the full peer list for registry swaps while the state names stay capped" do
    chi = api("many")
    205.times { |n| chi.peer("p#{n}") }

    expect(chi.names[:peers].size).to eq(described_class::NAMES_MAX)
    expect(chi.peer_names.size).to eq(205)
    expect(chi.peer_names).to all(be_frozen)
  end

  it "gives valid UTF-8 for a label of any bytes, so the state's JSON still builds" do
    labels = ["bad \xFF label".b, (+"bad \xC3 too").force_encoding(Encoding::UTF_8),
              "caf\xE9".dup.force_encoding(Encoding::ISO_8859_1)]
    names = labels.map do |label|
      chi = api("odd")
      chi.tool_source(call: ->(*) { "" }, acts_as: ->(*) { "" }, label: label)
      chi.names
    end

    sources = names.flat_map { |each| each[:tool_sources] }
    expect(sources).to all(satisfy { |name| name.encoding == Encoding::UTF_8 && name.valid_encoding? })
    expect(sources).to eq(["bad \uFFFD label", "bad \uFFFD too", "caf\u00E9"])
    expect { JSON.generate(names) }.not_to raise_error
  end

  it "reads its names and counts at #commit! before registering anything: a raise there leaves nothing live" do
    chi = api("early")
    chi.command("/early", "e") { |_args, _ctx| "" }
    allow(chi).to receive(:name_all).and_raise(RuntimeError, "boom")

    expect { chi.commit! }.to raise_error(RuntimeError, "boom")
    expect(registries.commands.entries.map(&:name)).not_to include("/early")
  end

  it "keeps the names it read at #commit!" do
    chi = api("kept")
    chi.command("/kept", "k") { |_args, _ctx| "" }
    chi.commit!

    expect(chi.names).to eq(commands: ["/kept"])
    expect(chi.names).to equal(chi.names)
  end

  it "copies a name, never freezing the plugin's own string" do
    name = +"probe"
    chi = api("own")
    chi.peer(name)

    expect(chi.names[:peers]).to eq(["probe"])
    expect(name).not_to be_frozen
  end
end
