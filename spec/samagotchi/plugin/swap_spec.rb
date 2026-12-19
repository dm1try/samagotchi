# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin/loader"
require "samagotchi/plugin/swap"
require "samagotchi/commands/registry"
require "samagotchi/tools/registry"
require "samagotchi/hooks/registry"
require "samagotchi/plugin/prompt_sections"
require "samagotchi/peer_registry"

# Plugin::Swap: one bundle's switch to a new build through the registries,
# all or nothing, commands in their old place.
RSpec.describe Samagotchi::Plugin::Swap do
  let(:loader) { Samagotchi::Plugin::Loader }
  let(:registries) do
    Samagotchi::Plugin::Registries.new(commands: Samagotchi::Commands::Registry.new, tools: Samagotchi::Tools::Registry.new,
                                       hooks: Samagotchi::Hooks::Registry.new, services: Samagotchi::Plugin::Services.new,
                                       prompt_sections: Samagotchi::Plugin::PromptSections.new,
                                       peer_registry: Samagotchi::PeerRegistry.new)
  end

  def version(word, tool: "spikey_ping", extra_command: nil, section: "teach", peer: nil)
    <<~RUBY
      class Plugin
        def register(chi)
          chi.command("/spikey", "spikey") { |_args, _ctx| "spikey #{word}" }
          #{"chi.peer(#{peer.inspect})" if peer}
          #{"chi.prompt_section(#{section.inspect}) { |_ctx| 'teach #{word}' }" if section}
          #{"chi.command(#{extra_command.inspect}, 'more') { |_a, _c| 'more' }" if extra_command}
          chi.tool(#{tool.inspect}, "ping", params: { text: { type: "string" } }) { |_args, _ctx| "pong #{word}" }
          chi.on(:before_turn) { |event| (event[:marks] ||= []) << #{word.inspect} }
        end
      end
    RUBY
  end

  def source(name, text) = Samagotchi::Plugin::Source.of_texts([["plugin.rb", "/bundles/#{name}/plugin/plugin.rb", text]])

  def load(name, text)
    loader.register_source(name, source(name, text), registries, settings: {}, namespace: loader.fresh_namespace(name))
  end

  def build(name, text)
    loader.build(name, source(name, text), registries, settings: {}, namespace: loader.fresh_namespace(name), reload: true)
  end

  def snapshot
    { commands: registries.commands.entries, tools: registries.tools.registered,
      handlers: registries.tools.registered.map(&:handler),
      hooks: registries.hooks.bundle_hook_names(:before_turn), index: registries.tools.index, sections: sections,
      peers: registries.peer_registry.names }
  end

  def sections = registries.prompt_sections.render("s1").to_h { |built| [built.name, built.text] }

  def marks
    event = {}
    registries.hooks.fire(:before_turn, event)
    event[:marks]
  end

  before do
    registries.commands.register("/help", "core")
    load("azzz", "class Plugin\n  def register(chi) = chi.command('/azzz', 'a') { |_a, _c| 'a' }\nend\n")
    load("spikey", version("v1"))
    load("zzz", "class Plugin\n  def register(chi) = chi.command('/zzz', 'z') { |_a, _c| 'z' }\nend\n")
  end

  it "can't build a version of a bundle that runs without reload: (the names are taken)" do
    expect { loader.build("spikey", source("spikey", version("v2")), registries, settings: {}, namespace: Module.new) }
      .to raise_error(ArgumentError, /already registered \(spikey\)/)
  end

  it "builds with reload: true and commits nothing" do
    before = snapshot
    build("spikey", version("v2", extra_command: "/spikey-new"))
    expect(snapshot).to eq(before)
  end

  it "switches every registry to the new version, keeping the command order" do
    result = described_class.call(registries, bundle: "spikey", api: build("spikey", version("v2", extra_command: "/spikey-new")))

    expect(registries.commands.entries.map(&:name)).to eq(%w[/help /azzz /spikey /spikey-new /zzz])
    expect(registries.commands.lookup("/spikey").handler.call("")).to eq("spikey v2")
    expect(registries.tools["spikey_ping"].handler.call({ name: "spikey_ping", args: {} }, nil)).to eq("pong v2")
    expect(marks).to eq(["v2"])
    expect(sections).to eq("teach" => "teach v2")
    expect(result.tools_changed).to be false
    expect(result.commands_removed.map(&:name)).to eq(["/spikey"])
    expect(result.hooks_removed.size).to eq(1)
  end

  it "swaps services in the same step and restores them when a later step raises" do
    old = Samagotchi::Plugin::Service.new("spikey:old", bundle: "spikey") { :old }
    registries.services.add(old)
    before = registries.services.to_a
    api = build("spikey", version("v2"))
    new_service = Samagotchi::Plugin::Service.new("spikey:new", bundle: "spikey") { :new }
    allow(api).to receive(:services).and_return([new_service])

    allow_any_instance_of(Samagotchi::Hooks::Registry).to receive(:swap_bundle).and_raise(RuntimeError, "half way")
    expect { described_class.call(registries, bundle: "spikey", api: api) }.to raise_error(RuntimeError, "half way")
    expect(registries.services.to_a).to eq(before)
  end

  it "keeps undoing when one restore raises, logs it, and raises the step's own error" do
    before = snapshot
    api = build("spikey", version("v2", extra_command: "/spikey-new"))
    allow(registries.hooks).to receive(:swap_bundle).and_raise(RuntimeError, "half way")
    allow(registries.peer_registry).to receive(:restore_bundle).and_raise(RuntimeError, "undo broke")
    allow(Samagotchi::Log).to receive(:warn)

    expect { described_class.call(registries, bundle: "spikey", api: api) }.to raise_error(RuntimeError, "half way")
    expect(snapshot).to eq(before)
    expect(Samagotchi::Log).to have_received(:warn)
      .with(:plugins, "plugin_swap_undo_failed", hash_including(bundle: "spikey", error: "RuntimeError", msg: "undo broke"))

    expect { described_class.out(registries, bundle: "spikey") }.to raise_error(RuntimeError, "half way")
    expect(snapshot).to eq(before)
  end

  it "swaps a bundle's peer names and restores them if the hooks step fails" do
    described_class.out(registries, bundle: "spikey")
    load("spikey", version("v1", peer: "oldpeer"))
    before = snapshot
    api = build("spikey", version("v2", peer: "newpeer"))

    allow_any_instance_of(Samagotchi::Hooks::Registry).to receive(:swap_bundle).and_raise(RuntimeError, "half way")
    expect { described_class.call(registries, bundle: "spikey", api: api) }.to raise_error(RuntimeError, "half way")
    expect(snapshot).to eq(before)

    allow_any_instance_of(Samagotchi::Hooks::Registry).to receive(:swap_bundle).and_call_original
    described_class.call(registries, bundle: "spikey", api: build("spikey", version("v2", peer: "newpeer")))
    expect(registries.peer_registry.names).to eq(["newpeer"])

    before_out = snapshot
    allow_any_instance_of(Samagotchi::Hooks::Registry).to receive(:swap_bundle).and_raise(RuntimeError, "half way")
    expect { described_class.out(registries, bundle: "spikey") }.to raise_error(RuntimeError, "half way")
    expect(snapshot).to eq(before_out)

    allow_any_instance_of(Samagotchi::Hooks::Registry).to receive(:swap_bundle).and_call_original
    described_class.out(registries, bundle: "spikey")
    expect(registries.peer_registry.names).to eq([])
  end

  it "checks an annotation's command before any swap, and changes nothing when it fails" do
    before = snapshot
    bad = version("v2").sub("chi.command(\"/spikey\"", "chi.annotation(\"Ask\", command: \"/nope\")\n    chi.command(\"/spikey\"")
    expect { described_class.call(registries, bundle: "spikey", api: build("spikey", bad)) }
      .to raise_error(ArgumentError, %r{annotation Ask: /nope is not a command this plugin registers})
    expect(snapshot).to eq(before)
  end

  it "keeps a good annotation, and lets the switched-in version replace its tools" do
    good = version("v2").sub("chi.command(\"/spikey\"", "chi.annotation(\"Ask\", command: \"/spikey\")\n    chi.command(\"/spikey\"")
    api = build("spikey", good)
    described_class.call(registries, bundle: "spikey", api: api)
    expect(registries.commands.lookup("/spikey").annotations.map(&:label)).to eq(["Ask"])

    api.replace_tools { |set| set.tool("spikey_late", "late") { |_args, _ctx| "late" } }
    expect(registries.tools.by_source("spikey").map(&:name)).to eq(["spikey_late"])
  end

  it "says the tools changed when a schema did" do
    result = described_class.call(registries, bundle: "spikey", api: build("spikey", version("v2", tool: "spikey_pong")))
    expect(result.tools_changed).to be true
    expect(registries.tools.by_source("spikey").map(&:name)).to eq(["spikey_pong"])
  end

  {
    "the tools" => [Samagotchi::Tools::Registry, :register],
    "the index refresh" => [Samagotchi::Tools::Registry, :refresh_index_loaded!],
    "the prompt sections" => [Samagotchi::Plugin::PromptSections, :swap_bundle],
    "the hooks" => [Samagotchi::Hooks::Registry, :swap_bundle]
  }.each do |step, (owner, method)|
    it "leaves every registry as it was, commands in their old order, when #{step} raise half way" do
      registries.tools.index = Samagotchi::Tools::Registry::Index.new(source: "index", call_name: "call_tool", groups: [],
                                                                      loaded: registries.tools.registered)
      before = snapshot
      # A renamed tool: the old one is dropped, then the new one registered.
      api = build("spikey", version("v2", tool: "spikey_pong", extra_command: "/spikey-new"))
      allow_any_instance_of(owner).to receive(method).and_raise(RuntimeError, "half way")

      expect { described_class.call(registries, bundle: "spikey", api: api) }.to raise_error(RuntimeError, "half way")
      expect(snapshot).to eq(before)
      expect(registries.commands.entries.map(&:name)).to eq(%w[/help /azzz /spikey /zzz])
      expect(registries.tools["spikey_ping"].handler.call({ name: "spikey_ping", args: {} }, nil)).to eq("pong v1")
      expect(marks).to eq(["v1"])
      expect(sections).to eq("teach" => "teach v1")
    end
  end

  it "gives each new section its seed, which stands in when its block fails before any good text" do
    api = build("spikey", version("v2", section: "fresh").sub("'teach v2'", "raise('boom')"))
    described_class.call(registries, bundle: "spikey", api: api, seeds: { "fresh" => "seeded" })
    allow(Samagotchi::Log).to receive(:warn)
    expect(sections).to eq("fresh" => "seeded")
  end

  it "takes a bundle's sections out with .out, and puts them back when a later step raises" do
    allow_any_instance_of(Samagotchi::Hooks::Registry).to receive(:swap_bundle).and_raise(RuntimeError, "half way")
    expect { described_class.out(registries, bundle: "spikey") }.to raise_error(RuntimeError, "half way")
    expect(sections).to eq("teach" => "teach v1")

    allow_any_instance_of(Samagotchi::Hooks::Registry).to receive(:swap_bundle).and_call_original
    described_class.out(registries, bundle: "spikey")
    expect(sections).to eq({})
    expect(registries.prompt_sections.names("spikey")).to eq([])
  end
end
