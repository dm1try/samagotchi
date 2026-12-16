# frozen_string_literal: true

require "samagotchi/model_catalog"

# The hosts' listings as `chi models` (and GET /api/models) shows them: one
# row per listed id, spelled so that it routes back to the host that listed it.
RSpec.describe Samagotchi::ModelCatalog do
  let(:registry) do
    Samagotchi::HostRegistry.new(hosts_config: {
      "default" => { host: "localhost", port: 8080 },
      "qwen3" => { host: "qwen.test", port: 8081 },
      "openai" => { host: "openai.test", port: 8082 },
      "box" => { host: "box.test", port: 8083 }
    }, env: {})
  end
  let(:aliases) { { "shadowed-id" => "box:big", "small" => "box:gemma-small", "fast" => "gemma-4" } }
  let(:lists) do
    {
      "default" => %w[gemma-4 qwen3:8b x:free x:batch openai/gpt-4o shadowed-id big],
      "qwen3" => %w[qwen3-14b],
      "openai" => [],
      "box" => %w[big other:batch]
    }
  end
  let(:results) { registry.list_all_models }

  before do
    allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return(aliases)
    lists.each do |host, ids|
      allow(registry.entries[host].client).to receive(:list_models).and_return(ids.map { |id| { "id" => id } })
    end
  end

  def info(id) = Samagotchi::LLM::ModelInfo.new(id: id, context_window: nil, supports_tools: nil, raw: {})

  describe ".listing" do
    it "orders the default host first, then the others by name, and leaves :batch ids out" do
      listing = described_class.listing(results, registry: registry)

      expect(listing.rows.map { |row| [row.host, row.id] }).to eq([
        %w[default gemma-4], %w[default qwen3:8b], %w[default x:free], %w[default openai/gpt-4o],
        %w[default shadowed-id], %w[default big], %w[box big], %w[qwen3 qwen3-14b], %w[qwen3 qwen3-14b]
      ])
      # qwen3 lists one id: its served row comes first (box's :batch id counts, so box has none).
      expect(listing.rows.select(&:served).map(&:ref)).to eq(["qwen3:served"])
      expect(listing.warnings).to eq([])
    end

    it "spells a default-host id bare unless it has a ':', and every other host's as host:id" do
      refs = described_class.listing(results, registry: registry).rows.map(&:ref)

      expect(refs).to eq(%w[gemma-4 default:qwen3:8b default:x:free openai/gpt-4o shadowed-id big box:big qwen3:served qwen3:qwen3-14b])
    end

    it "notes a host's error as a warning" do
      listing = described_class.listing({ "default" => Samagotchi::HostRegistry::HostListing.new(models: [info("a")]),
                                          "box" => Samagotchi::HostRegistry::HostListing.new(models: [], error: "connection refused") }, registry: registry)

      expect(listing.rows.map(&:ref)).to eq(%w[default:served a])
      expect(listing.warnings).to eq(["box: connection refused"])
    end
  end

  context "with ids declared under hosts.<name>.models" do
    let(:registry) do
      Samagotchi::HostRegistry.new(hosts_config: {
        "default" => { host: "localhost", port: 8080 },
        "box" => { host: "box.test", port: 8083, models: Samagotchi::HostModel.parse_map(%w[rr/X big], "box") },
        "down" => { host: "down.test", port: 8084, models: Samagotchi::HostModel.parse_map(%w[rr/z], "down") }
      }, env: {})
    end
    let(:lists) { { "default" => %w[gemma-4], "box" => %w[small big], "down" => [] } }

    before { allow(registry.entries["down"].client).to receive(:list_models).and_raise("connection refused") }

    it "lists them first under their host, once, marked configured; an errored host's unavailable, with its warning" do
      listing = described_class.listing(results, registry: registry)

      expect(listing.rows.map { |r| [r.ref, r.configured, r.unavailable] })
        .to eq([["default:served", false, false], ["gemma-4", false, false], ["box:rr/X", true, false], ["box:big", true, false],
                ["box:small", false, false], ["down:rr/z", true, true]])
      expect(listing.warnings).to eq(["down: connection refused"])
    end

    it "adds configured: true to those rows in the JSON payload, and unavailable: true to a down host's" do
      models = described_class.payload(results, registry: registry, default_name: "gemma-4")[:models]

      expect(models.first(4)).to eq([{ name: "default:served", host: "default", id: "gemma-4", served: true },
                                     { name: "gemma-4", host: "default", id: "gemma-4" },
                                     { name: "box:rr/X", host: "box", id: "rr/X", configured: true },
                                     { name: "box:big", host: "box", id: "big", configured: true }])
      expect(models.last).to eq({ name: "down:rr/z", host: "down", id: "rr/z", configured: true, unavailable: true })
    end

    it "names a default declared on a down host by its row" do
      payload = described_class.payload(results, registry: registry, default_name: "down:RR/Z")

      expect(payload[:default]).to eq("down:rr/z")
    end
  end

  describe ".payload" do
    let(:payload) { described_class.payload(results, registry: registry, default_name: "gemma-4") }

    it "routes every offered row back to the host and id that listed it" do
      offered = payload[:models].reject { |row| row[:shadowed_by] }

      expect(offered.size).to eq(8)
      offered.each do |row|
        target = registry.resolve(row[:name])
        expect([target.entry.name, target.bare_model]).to eq([row[:host], row[:id]]), row[:name]
      end
    end

    it "marks a row an alias of the same name shadows" do
      expect(payload[:models].select { |row| row[:shadowed_by] })
        .to eq([{ name: "shadowed-id", host: "default", id: "shadowed-id", shadowed_by: "shadowed-id" }])
    end

    it "lists the aliases under the host their target goes to, with the ref they resolve to" do
      expect(payload[:aliases]).to eq([
        { name: "fast", ref: "gemma-4", host: "default" },
        { name: "shadowed-id", ref: "box:big", host: "box" },
        { name: "small", ref: "box:gemma-small", host: "box" }
      ])
    end

    it "reports the default as its listed row's name, or the resolved ref; an alias default keeps its typed name" do
      expect(payload).to include(default: "gemma-4", default_typed: nil, default_host: "default")
      expect(described_class.payload(results, registry: registry, default_name: "default:GEMMA-4"))
        .to include(default: "gemma-4", default_typed: nil)
      expect(described_class.payload(results, registry: registry, default_name: "small"))
        .to include(default: "box:gemma-small", default_typed: "small")
      expect(described_class.payload(results, registry: registry, default_name: "fast"))
        .to include(default: "gemma-4", default_typed: "fast")
      expect(described_class.payload(results, registry: registry, default_name: nil)).to include(default: nil)
    end

    it "keeps the warnings as an array" do
      failing = { "default" => Samagotchi::HostRegistry::HostListing.new(models: [info("gemma-4")]), "box" => Samagotchi::HostRegistry::HostListing.new(models: [], error: "no answer in 4 s") }

      expect(described_class.payload(failing, registry: registry, default_name: "gemma-4")[:warnings])
        .to eq(["box: no answer in 4 s"])
    end
  end

  describe ".aliases" do
    it "lists aliases with their resolved ref and host availability" do
      allow(Samagotchi::ConfigFile).to receive(:model_aliases)
        .and_return("fast" => "gemma-4", "small" => "box:gemma-small", "lost" => "qwen3:model")
      results = {
        "default" => Samagotchi::HostRegistry::HostListing.new(models: [info("gemma-4")]),
        "box" => Samagotchi::HostRegistry::HostListing.new(models: [], error: "connection refused")
      }

      expect(described_class.aliases(registry, results: results)).to eq([
        { name: "fast", ref: "gemma-4", host: "default" },
        { name: "small", ref: "box:gemma-small", host: "box", unavailable: true },
        { name: "lost", ref: "qwen3:model", host: "qwen3", unknown: true }
      ])
    end

    it "marks aliases to unknown hosts without mistaking a listed colon model for a host" do
      registry = Samagotchi::HostRegistry.new(hosts_config: {
        "default" => { host: "localhost", port: 8080 },
        "box" => { host: "box.test", port: 8083 }
      }, env: {})
      allow(Samagotchi::ConfigFile).to receive(:model_aliases)
        .and_return("dbad" => "nohost:org/x", "simple" => "nohost:x", "tag" => "qwen3:8b")
      results = {
        "default" => Samagotchi::HostRegistry::HostListing.new(models: [info("qwen3:8b")]),
        "box" => Samagotchi::HostRegistry::HostListing.new(models: [info("big")])
      }

      expect(described_class.aliases(registry, results: results)).to eq([
        { name: "tag", ref: "qwen3:8b", host: "default" },
        { name: "dbad", ref: "nohost:org/x", host: "nohost", unknown: true },
        { name: "simple", ref: "nohost:x", host: "nohost", unknown: true }
      ])
      expect(described_class.payload(results, registry: registry, default_name: nil)[:aliases]).to eq([
        { name: "tag", ref: "qwen3:8b", host: "default" },
        { name: "dbad", ref: "nohost:org/x", host: "nohost" },
        { name: "simple", ref: "nohost:x", host: "nohost" }
      ])
    end

    it "keeps an unconfigured colon-tag alias on the default host until a successful list rules it out" do
      registry = Samagotchi::HostRegistry.new(hosts_config: {
        "default" => { host: "localhost", port: 8080 },
        "box" => { host: "box.test", port: 8083 }
      }, env: {})
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return("tag" => "qwen3:8b")
      empty_default = Samagotchi::HostRegistry::HostListing.new(models: [info("gemma-4")])
      default_down = Samagotchi::HostRegistry::HostListing.new(models: [], error: "connection refused")
      box_listing = Samagotchi::HostRegistry::HostListing.new(models: [info("box-model")])

      expect(described_class.aliases(registry, results: {
        "default" => empty_default, "box" => box_listing
      })).to eq([{ name: "tag", ref: "qwen3:8b", host: "qwen3", unknown: true }])

      expect(described_class.aliases(registry, results: {
        "default" => default_down, "box" => box_listing
      })).to eq([{ name: "tag", ref: "qwen3:8b", host: "default", unavailable: true }])

      expect(described_class.aliases(registry)).to eq([{ name: "tag", ref: "qwen3:8b", host: "default" }])
      expect(described_class.aliases(registry, results: {}))
        .to eq([{ name: "tag", ref: "qwen3:8b", host: "default" }])
    end
  end

  # A host whose own listing names exactly one id gets a "host:served" row
  # (the model value `served`: whatever it serves now).
  describe "the served row" do
    let(:registry) do
      Samagotchi::HostRegistry.new(hosts_config: {
        "main" => { host: "localhost", port: 8080, models: Samagotchi::HostModel.parse_map(%w[q4 q8 qwen-x], "main") },
        "lab" => { host: "lab.test", port: 8081 },
        "down" => { host: "down.test", port: 8084 }
      }, env: {})
    end
    let(:aliases) { { "splash" => "main:served" } }
    let(:lists) { { "main" => %w[q8], "lab" => %w[a b], "down" => [] } }

    before { allow(registry.entries["down"].client).to receive(:list_models).and_raise("connection refused") }

    it "is offered for a host listing one id, whatever it declares, first under it; never for several or a failed one" do
      rows = described_class.listing(results, registry: registry).rows

      expect(rows.select(&:served).map { |r| [r.ref, r.host, r.id] }).to eq([%w[main:served main q8]])
      expect(rows.first.ref).to eq("main:served")
    end

    it "is never shadowed, and a served default (bare, host:served or an alias of it) is its row" do
      payload = described_class.payload(results, registry: registry, default_name: "main:served")

      expect(payload[:models].first).to eq({ name: "main:served", host: "main", id: "q8", served: true })
      expect(payload[:default]).to eq("main:served")
      expect(described_class.payload(results, registry: registry, default_name: "served")[:default]).to eq("main:served")
      expect(described_class.payload(results, registry: registry, default_name: "splash"))
        .to include(default: "main:served", default_typed: "splash")
      # The id it resolves to keeps its own row as the default's name.
      expect(described_class.payload(results, registry: registry, default_name: "q8")[:default]).to eq("q8")
      expect(described_class.payload(results, registry: registry, default_name: "lab:served")[:default]).to eq("lab:served")
    end

    it "is in chi web's models as host:served with its id, and a served default is named by it, not unshifted" do
      listing = described_class.listing(results, registry: registry)
      %w[served main:served splash].each do |default|
        models, named = described_class.web_models(listing, registry: registry, default: default)

        expect(named).to eq("main:served"), default
        expect(models.count { |m| m[:name] == "main:served" }).to eq(1)
        expect(models.first).to eq({ name: "main:served", host: "main", id: "q8", served: true })
      end
      models, named = described_class.web_models(listing, registry: registry, default: "lab:served")
      expect(named).to eq("lab:served")
      expect(models.first).to eq({ name: "lab:served", host: nil, id: "lab:served" })
    end

    it "leaves chi web's default as it was while the hosts are still listing" do
      expect(described_class.web_models(nil, registry: registry, default: "main:served"))
        .to eq([[{ name: "main:served", host: nil, id: "main:served" }], "main:served"])
    end
  end
end
