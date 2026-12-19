# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin/loader"
require "samagotchi/plugin/swap"
require "samagotchi/plugin/reload_check"
require "samagotchi/plugin/reload_words"
require "samagotchi/plugin_tasks"
require "samagotchi/commands/registry"
require "samagotchi/tools/registry"
require "samagotchi/tools/tool_index"
require "samagotchi/hooks/registry"
require "samagotchi/toolkit"
require "samagotchi/peer_registry"
require "samagotchi/system_one/judgments"
require "samagotchi/bridge/audience_contract"
require "samagotchi/testing/install"

# The ratchet over what a plugin registers (Api#counts): a new kind fails
# here until every hand list knows it: ReloadWords::COUNT_WORDS, Api#names,
# Testing::Install::Registered, Plugin::Swap's steps (call fills, out
# empties, a raise at any step changes nothing). ReloadCheck::OUT_OF_SCOPE
# is the list of kinds that cannot reload (none today).
RSpec.describe "Plugin kinds ratchet" do
  let(:bundle) { "kinds" }
  let(:tools) { Samagotchi::Tools::Registry.new }
  let(:plugin_tasks) do
    Samagotchi::PluginTasks.new(clock: -> { 0.0 }, synchronize_events: ->(&block) { block.call }, announce: ->(*) {},
                                emit: ->(*) {}, show_card: ->(*) {}, tools: -> { tools }, notify: ->(*) {}, tools_changed: -> {})
  end
  let(:registries) do
    tasks = plugin_tasks
    Samagotchi::Plugin::Registries.new(
      commands: Samagotchi::Commands::Registry.new, tools: tools, hooks: Samagotchi::Hooks::Registry.new,
      services: Samagotchi::Plugin::Services.new, plugin_tasks: tasks,
      init: lambda { |name, label, plugin_label, provides_tools:, quiet:, timeout:, failed: nil, &block|
        tasks.add(bundle: name, label: label, plugin_label: plugin_label, provides_tools: provides_tools, quiet: quiet,
                  timeout: timeout, failed: failed, &block)
      },
      toolkits: Samagotchi::Toolkit::PluginKits.new, tool_index: Samagotchi::Tools::ToolIndex.new,
      prompt_sections: Samagotchi::Plugin::PromptSections.new, judgments: Samagotchi::SystemOne::Judgments.new,
      peer_registry: Samagotchi::PeerRegistry.new, audiences: Samagotchi::Bridge::AudienceContract::Declared.new
    )
  end

  # Every kind, each name its version's own (the hooks: their priority).
  def version(word, priority)
    contract = Samagotchi::Bridge::AudienceContract::VERSION
    <<~RUBY
      class Plugin
        def register(chi)
          chi.annotation("Ask #{word}", command: "/kinds-#{word}")
          chi.command("/kinds-#{word}", "k") { |_args, _ctx| "#{word}" }
          chi.tool("kinds_#{word}", "t", params: {}) { |_args, _ctx| "#{word}" }
          chi.on(:before_turn, priority: #{priority}) { |_event| nil }
          chi.service(:#{word}) { :up }
          chi.init("setup #{word}") { |_ctx| nil }
          chi.toolkit("kinds-#{word}", base: "full")
          chi.prompt_section("teach_#{word}") { |_ctx| "teach #{word}" }
          chi.tool_source(call: ->(*) { "" }, acts_as: ->(*) { "" }, label: "source #{word}")
          chi.peer("peer#{word}")
          chi.audience("participant", contract: #{contract}, interest: %w[generation_chunk], outputs: %w[generation_chunk],
                                      projector: ->(_viewer) { Object.new }, fold: -> { Object.new })
          chi.judgment("fit_#{word}", questions: { "ok" => { type: "noul", instructions: "Is it fine?" } })
        end
      end
    RUBY
  end

  def source(text) = Samagotchi::Plugin::Source.of_texts([["plugin.rb", "/bundles/#{bundle}/plugin/plugin.rb", text]])
  def namespace = Samagotchi::Plugin::Loader.fresh_namespace(bundle)
  def load(text) = Samagotchi::Plugin::Loader.register_source(bundle, source(text), registries, settings: {}, namespace: namespace)

  # As Plugin::Reload#build: the build's services and judgments on lists of its own.
  def build(text)
    copy = registries.dup
    copy.services = Samagotchi::Plugin::Services.new
    copy.judgments = Samagotchi::SystemOne::Judgments.new
    Samagotchi::Plugin::Loader.build(bundle, source(text), copy, settings: {}, namespace: namespace, reload: true)
  end

  def own(entries) = entries.select { |entry| entry.source == bundle }

  # What the bundle holds in each registry, by Api#counts kind: a new kind
  # with no reader here fails "every kind has a reader".
  def readers
    {
      commands: -> { own(registries.commands.entries).map(&:name) },
      annotations: -> { own(registries.commands.entries).flat_map { |entry| entry.annotations.map(&:label) } },
      tools: -> { registries.tools.by_source(bundle).map(&:name) },
      hooks: lambda {
        registries.hooks.bundle_events.flat_map { |event| registries.hooks.bundle_hook_names(event).select { |row| row[0] == bundle } }
      },
      services: -> { registries.services.to_a.select { |service| service.bundle == bundle }.map(&:name) },
      inits: -> { plugin_tasks.tasks.select { |task| task.bundle == bundle }.map(&:label) },
      toolkits: -> { own(registries.toolkits.to_a).map(&:name) },
      prompt_sections: -> { registries.prompt_sections.names(bundle) },
      tool_sources: -> { registries.tool_index.sources.select { |item| item.bundle == bundle }.map(&:label) },
      peers: -> { registries.peer_registry.bundle_names(bundle) },
      audiences: -> { registries.audiences.all.select { |declaration| declaration.bundle == bundle } },
      judgments: -> { %w[v1 v2].map { |word| "#{bundle}.fit_#{word}" }.select { |name| registries.judgments.declared?(name) } }
    }
  end

  def holds = readers.transform_values(&:call)
  def snapshot = holds.merge(order: registries.commands.entries.map(&:name), index: registries.tools.index)
  def swappable(counts) = counts.keys - Samagotchi::Plugin::ReloadCheck::OUT_OF_SCOPE

  after { registries.services.stop_all }

  describe "the hand lists" do
    let(:counts) { build(version("v2", 12)).counts }

    it "the spec plugin registers every kind" do
      expect(counts.values).to all(be_positive)
    end

    it "every kind has words (ReloadWords::COUNT_WORDS)" do
      expect(Samagotchi::Plugin::ReloadWords::COUNT_WORDS.keys).to match_array(counts.keys)
    end

    it "every kind has names (Api#names), annotations by their command" do
      expect(build(version("v2", 12)).names.keys).to match_array(counts.keys - [:annotations])
    end

    it "every kind is in Testing::Install.registered, but these three" do
      # annotations: each Command's labels; services and judgments: not
      # reported to a bundle's specs yet.
      skipped = %i[annotations services judgments]
      load(version("v1", 11))
      registered = Samagotchi::Testing::Install.registered(registries, bundle, [{ label: "setup v1" }])
      expect(registered.to_h.keys).to include(*(counts.keys - skipped))
      reported = (counts.keys - skipped).reject do |kind|
        value = registered.public_send(kind)
        value.is_a?(Hash) ? value.values.all?(&:empty?) : value.empty?
      end
      expect(reported).to match_array(counts.keys - skipped)
      expect(registered.commands.first.labels).to eq(["Ask v1"])
    end

    it "every kind has a reader here (a new one: add it, and to Plugin::Swap)" do
      expect(readers.keys).to match_array(counts.keys)
    end
  end

  describe "Plugin::Swap" do
    it ".call fills every kind it can reload and .out empties it" do
      load(version("v1", 11))
      Samagotchi::Plugin::Swap.out(registries, bundle: bundle)
      expect(holds.values).to all(be_empty)

      api = build(version("v2", 12))
      Samagotchi::Plugin::Swap.call(registries, bundle: bundle, api: api)
      filled = holds.reject { |_kind, held| held.empty? }.keys
      expect(filled).to match_array(swappable(api.counts))

      Samagotchi::Plugin::Swap.out(registries, bundle: bundle)
      expect(holds.values).to all(be_empty)
    end

    it ".call puts the new version's entries in every kind's place" do
      load(version("v1", 11))
      before = holds
      api = build(version("v2", 12))
      Samagotchi::Plugin::Swap.call(registries, bundle: bundle, api: api)
      after = holds
      changed = after.keys.reject { |kind| after[kind] == before[kind] }
      expect(changed).to match_array(swappable(api.counts))
    end

    # The 12 steps, each made to raise in turn.
    steps = {
      "commands" => [->(r) { r.commands }, :swap_source],
      "tools" => [->(_r) { Samagotchi::Plugin::ToolSpec }, :swap],
      "the tool index refresh" => [->(r) { r.tools }, :refresh_index_loaded!],
      "prompt sections" => [->(r) { r.prompt_sections }, :swap_bundle],
      "toolkits" => [->(r) { r.toolkits }, :swap_bundle],
      "peers" => [->(r) { r.peer_registry }, :swap_bundle],
      "services" => [->(r) { r.services }, :swap_bundle],
      "init tasks" => [->(r) { r.plugin_tasks }, :swap_bundle],
      "the tool source" => [->(r) { r.tool_index }, :swap_source],
      "judgments" => [->(r) { r.judgments }, :swap_bundle],
      "audiences" => [->(r) { r.audiences }, :swap_bundle],
      "hooks" => [->(r) { r.hooks }, :swap_bundle]
    }

    steps.each do |step, (target, method)|
      it "leaves every registry as it was when #{step} raise, for .call and .out" do
        load(version("v1", 11))
        registries.tools.index = Samagotchi::Tools::Registry::Index.new(source: "index", call_name: "call_tool", groups: [],
                                                                        loaded: registries.tools.registered)
        before = snapshot
        api = build(version("v2", 12))
        allow(target.call(registries)).to receive(method).and_raise(RuntimeError, "half way")

        expect { Samagotchi::Plugin::Swap.call(registries, bundle: bundle, api: api) }.to raise_error(RuntimeError, "half way")
        expect(snapshot).to eq(before)
        expect { Samagotchi::Plugin::Swap.out(registries, bundle: bundle) }.to raise_error(RuntimeError, "half way")
        expect(snapshot).to eq(before)
      end
    end
  end
end
