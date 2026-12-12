# frozen_string_literal: true

require "spec_helper"
require "samagotchi/commands/registry"
require "samagotchi/hooks/registry"
require "samagotchi/tools/registry"
require "samagotchi/plugin/tool_spec"

# Each registry a plugin reload swaps: one bundle's entries in one locked
# step, handing back what it removed, and an undo that puts the list back
# exactly as it was.
RSpec.describe "Swapping one bundle's registry entries" do
  describe Samagotchi::Commands::Registry do
    subject(:registry) { described_class.new }

    def bundle_entry(name, source) = registry.build(name, "#{name} of #{source}", anytime: false, source: source) { "#{name} new" }

    before do
      registry.register("/help", "core")
      registry.register("/azzz", "a", source: "azzz") { "a" }
      registry.register("/spikey", "s", source: "spikey") { "old" }
      registry.register("/spikey-two", "s2", source: "spikey") { "old two" }
      registry.register("/zzz", "z", source: "zzz") { "z" }
    end

    it "puts the new entries in the old ones' place, so the order holds" do
      removed = registry.swap_source("spikey", [bundle_entry("/spikey", "spikey"), bundle_entry("/spikey-new", "spikey")])

      expect(registry.entries.map(&:name)).to eq(%w[/help /azzz /spikey /spikey-new /zzz])
      expect(registry.lookup("/spikey").handler.call).to eq("/spikey new")
      expect(removed.map { |index, entry| [index, entry.name] }).to eq([[2, "/spikey"], [3, "/spikey-two"]])
    end

    it "puts a bundle that had no commands last" do
      registry.swap_source("fresh", [bundle_entry("/fresh", "fresh")])
      expect(registry.entries.map(&:name).last).to eq("/fresh")
    end

    it "restores the old list, entries and order, from what it removed" do
      before = registry.entries
      removed = registry.swap_source("spikey", [bundle_entry("/spikey-new", "spikey")])
      registry.restore_source("spikey", removed)

      expect(registry.entries).to eq(before)
      expect(registry.entries.zip(before)).to all(satisfy { |now, was| now.equal?(was) })
    end

    it "refuses a name another source holds and changes nothing" do
      before = registry.entries
      expect { registry.swap_source("spikey", [bundle_entry("/zzz", "spikey")]) }
        .to raise_error(ArgumentError, "command /zzz is already registered (zzz)")
      expect(registry.entries).to eq(before)
    end

    it "takes core's fallback's place as #register does, and gives it back on restore" do
      registry.register("/share", "core's stand-in", fallback: "install the participants bundle")
      before = registry.entries
      removed = registry.swap_source("spikey", [bundle_entry("/share", "spikey")])
      expect(registry.entries.count { |entry| entry.name == "/share" }).to eq(1)

      registry.restore_source("spikey", removed)
      expect(registry.entries).to eq(before)
    end

    it "keeps the names core held as a fallback after a bundle took one, and a registry built from its entries" do
      registry.register("/share", "share", fallback: "needs the bundle") { "x" }
      expect(registry.fallback_names).to eq(["/share"])
      registry.swap_source("participants", [bundle_entry("/share", "participants")])
      expect(registry.entries.map(&:fallback).compact).to be_empty
      expect(registry.fallback_names).to eq(["/share"])
      registry.swap_source("participants", [])
      expect(registry.lookup("/share").fallback).to eq("needs the bundle") # no command holds /share: core's stand-in is back
      fresh = described_class.new
      fresh.register("/share", "share", fallback: "needs it") { "x" }
      expect(described_class.new(entries: fresh.entries).fallback_names).to eq(["/share"])
    end

    it "puts core's stand-in back when a later swap's new side no longer holds its name, and its undo takes it away" do
      registry.register("/share", "core's stand-in", fallback: "install the participants bundle")
      registry.register("/other", "core's other")
      registry.swap_source("sharer", [bundle_entry("/share", "sharer"), bundle_entry("/s2", "sharer")])
      with_share = registry.entries

      removed = registry.swap_source("sharer", [bundle_entry("/s2", "sharer")])
      expect(registry.entries.select { |entry| entry.name == "/share" }.map(&:fallback)).to eq(["install the participants bundle"])
      registry.restore_source("sharer", removed)
      expect(registry.entries).to eq(with_share)
    end

    it "never swaps core's" do
      expect { registry.swap_source("core", []) }.to raise_error(ArgumentError)
    end

    it "lets a frozen registry refuse a change, as before" do
      frozen = described_class.new.tap { |reg| reg.register("/x", "x") }.freeze
      expect { frozen.register("/y", "y") }.to raise_error(FrozenError)
    end
  end

  describe Samagotchi::Hooks::Registry do
    subject(:registry) { described_class.new }

    def hook(event, mark, priority: 100) = { event: event, hook_name: "plugin.rb", priority: priority, proc: ->(e) { (e[:marks] ||= []) << mark } }

    def marks(event)
      payload = {}
      registry.fire(event, payload)
      payload[:marks]
    end

    before do
      registry.register_bundle("azzz", :before_turn, hook_name: "plugin.rb") { |e| (e[:marks] ||= []) << "a" }
      registry.register_bundle("spikey", :before_turn, hook_name: "plugin.rb") { |e| (e[:marks] ||= []) << "v1" }
      registry.register_bundle("spikey", :after_turn, hook_name: "plugin.rb") { |e| (e[:marks] ||= []) << "v1 after" }
    end

    it "swaps the bundle's hooks on every event and hands back what it removed" do
      removed = registry.swap_bundle("spikey", [hook(:before_turn, "v2")])

      expect(marks(:before_turn)).to eq(%w[a v2])
      expect(marks(:after_turn)).to be_nil
      expect(removed.map { |event, index, _| [event, index] }).to eq([[:before_turn, 1], [:after_turn, 0]])
    end

    it "restores the old hooks from what it removed" do
      removed = registry.swap_bundle("spikey", [hook(:before_turn, "v2"), hook(:session_end, "v2 end")])
      registry.restore_bundle("spikey", removed)

      expect(marks(:before_turn)).to eq(%w[a v1])
      expect(marks(:after_turn)).to eq(["v1 after"])
      expect(registry.bundle_events).to contain_exactly(:before_turn, :after_turn)
    end
  end

  describe Samagotchi::Plugin::ToolSpec, ".swap" do
    let(:registry) { Samagotchi::Tools::Registry.new }

    def spec(name, word, description: "d") = described_class.build(name, description) { |_args, _ctx| "#{name} #{word}" }

    def call(name) = registry[name].handler.call({ name: name, args: {} }, nil)

    before do
      registry.register("core_tool", schema: { name: "core_tool" }, handler: ->(*) { "core" })
      %w[s_keep s_change s_gone].each { |name| registry.register(name, source: "s", **spec(name, "v1").entry_fields(nil)) }
    end

    it "keeps an unchanged entry (a new handler), re-registers a changed one, drops a gone one, adds a new one" do
      keep = registry["s_keep"]
      result = described_class.swap(registry, "s", [spec("s_keep", "v2"), spec("s_change", "v2", description: "new"),
                                                    spec("s_new", "v2")], nil)

      expect(result[:changed]).to be true
      expect(registry["s_keep"]).to be(keep)
      expect(call("s_keep")).to eq("s_keep v2")
      expect(registry.by_source("s").map(&:name)).to contain_exactly("s_keep", "s_change", "s_new")
    end

    it "undoes all of it: the same entries, fields and order" do
      before = registry.registered
      handlers = before.to_h { |entry| [entry.name, entry.handler] }
      result = described_class.swap(registry, "s", [spec("s_keep", "v2"), spec("s_new", "v2")], nil)
      result[:undo].call

      expect(registry.registered).to eq(before)
      expect(registry.registered.zip(before)).to all(satisfy { |now, was| now.equal?(was) })
      expect(registry.registered.to_h { |entry| [entry.name, entry.handler] }).to eq(handlers)
    end

    it "undoes what it did when a register raises half way" do
      before = registry.registered.map(&:name)
      calls = 0
      allow(registry).to receive(:register).and_wrap_original do |original, *args, **kw, &blk|
        (calls += 1) == 2 ? raise("half way") : original.call(*args, **kw, &blk)
      end

      expect { described_class.swap(registry, "s", [spec("s_new", "v2"), spec("s_other", "v2")], nil) }
        .to raise_error(RuntimeError, "half way")
      expect(registry.registered.map(&:name)).to eq(before)
      expect(call("s_keep")).to eq("s_keep v1")
    end

    it ".differs? answers what .swap's changed: would, before anything is applied" do
      sets = { "same" => [spec("s_keep", "v2"), spec("s_change", "v2"), spec("s_gone", "v2")],
               "a schema" => [spec("s_keep", "v2"), spec("s_change", "v2", description: "new"), spec("s_gone", "v2")],
               "one gone" => [spec("s_keep", "v2"), spec("s_change", "v2")],
               "one new" => [spec("s_keep", "v2"), spec("s_change", "v2"), spec("s_gone", "v2"), spec("s_new", "v2")],
               "another's name" => [spec("s_keep", "v2"), spec("s_change", "v2"), spec("s_gone", "v2"), spec("core_tool", "v2")] }
      answers = sets.to_h do |label, specs|
        differs = described_class.differs?(registry, "s", specs)
        result = described_class.swap(registry, "s", specs, nil)
        result[:undo].call
        [label, [differs, result[:changed]]]
      end

      expect(answers.values).to all(satisfy { |differs, changed| differs == changed })
      expect(answers.transform_values(&:first)).to eq("same" => false, "a schema" => true, "one gone" => true, "one new" => true,
                                                      "another's name" => false)
    end

    it ".apply still answers changed: and skipped: alone" do
      expect(described_class.apply(registry, "s", [spec("s_keep", "v1")], nil).keys).to eq(%i[changed skipped])
    end
  end

  describe Samagotchi::Tools::Registry, "#refresh_index_loaded!" do
    let(:registry) { described_class.new }

    def add(name, source) = registry.register(name, schema: { name: name }, handler: ->(*) { name }, source: source)

    it "puts the bundle's entries now in its old ones' place and keeps the others" do
      add("a_tool", "a")
      old = add("s_tool", "s")
      add("z_tool", "z")
      registry.index = described_class::Index.new(source: "index", call_name: "call_tool", groups: [], loaded: registry.registered)

      registry.unregister("s_tool")
      fresh = add("s_tool", "s")
      add("s_more", "s")
      previous = registry.refresh_index_loaded!("s")

      expect(registry.index.loaded.map(&:name)).to eq(%w[a_tool s_tool s_more z_tool])
      expect(registry.index.loaded).to include(fresh)
      expect(registry.index.loaded).not_to include(old)
      expect(previous.loaded).to include(old)
    end

    it "does nothing without an index" do
      expect(registry.refresh_index_loaded!("s")).to be_nil
    end
  end
end
