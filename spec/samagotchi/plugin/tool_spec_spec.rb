# frozen_string_literal: true

require "samagotchi/plugin/api"

RSpec.describe Samagotchi::Plugin::ToolSpec do
  describe ".result_text" do
    def handler_result(value)
      fields = described_class.build("t", "t", label: "t") { value }.entry_fields(nil)
      fields[:handler].call({ name: "t", args: {} }, nil)
    end

    # Was Hash#inspect: {"a"=>1} on Ruby 3.3, {"a" => 1} on 3.4.
    it "gives a Hash or Array result as JSON, the same on every Ruby" do
      expect(handler_result({ "a" => 1, b: [nil, "x"] })).to eq('{"a":1,"b":[null,"x"]}')
      expect(handler_result([{ "a" => 1 }])).to eq('[{"a":1}]')
    end

    it "keeps a String (a ToolResult too) as it is and #to_s the rest" do
      tool_result = Samagotchi::Plugin::ToolResult.new("text")
      expect(handler_result(tool_result)).to equal(tool_result)
      expect(handler_result("plain")).to eq("plain")
      expect(handler_result(42)).to eq("42")
      expect(handler_result(nil)).to eq("")
    end
  end

  describe "refs:" do
    let(:call) { { name: "t", args: { "q" => "x" } } }

    it "gives a two-arg lambda the call's typed args and the run's tool_id, a one-arg one the args alone" do
      seen = []
      two = described_class.build("t", "t", refs: ->(args, tool_id) { seen << [args, tool_id] and [] }) { "ok" }
      one = described_class.build("t", "t", refs: ->(args) { seen << args and [] }) { "ok" }

      two.entry_fields(nil)[:refs].call(call, "t3")
      two.entry_fields(nil)[:refs].call(call)
      one.entry_fields(nil)[:refs].call(call, "t4")
      expect(seen).to eq([[{ "q" => "x" }, "t3"], [{ "q" => "x" }, nil], { "q" => "x" }])
    end
  end

  # Bundles call Api.tool_spec and read the spec as a Hash (the mcp
  # bundle's token estimate: spec[:schema]).
  it "is what Api.tool_spec gives, its fields read as a Hash's too" do
    spec = Samagotchi::Plugin::Api.tool_spec("t", "does t", params: { q: { type: "string", required: true } }) { "ok" }
    expect(spec).to be_a(described_class)
    expect(spec[:schema]).to equal(spec.schema)
    expect(spec[:name]).to eq("t")
    expect(spec[:nope]).to be_nil
    expect(spec.schema).to eq({ name: "t", description: "does t",
                                parameters: { type: "object", properties: { q: { type: "string", description: "" } },
                                              required: ["q"] } })
  end

  describe "participant:" do
    it "is :allow unless declared :deny, and goes to the registry's entry" do
      expect(described_class.build("t", "t") { "ok" }.participant).to eq(:allow)
      denied = described_class.build("t", "t", participant: :deny) { "ok" }
      expect(denied.participant).to eq(:deny)
      expect(denied.entry_fields(nil)[:participant]).to eq(:deny)
    end

    it "refuses any other value, a String too, at load" do
      ["deny", :owner, nil].each do |value|
        expect { described_class.build("t", "t", participant: value) { "ok" } }
          .to raise_error(ArgumentError, "tool t: participant must be :allow or :deny (got #{value.inspect})")
      end
    end

    # It never reaches the prompt: no rebuild, but the next call reads it.
    it "is swapped in place by .apply, not a change" do
      registry = Samagotchi::Tools::Registry.new
      described_class.apply(registry, "notes", [described_class.build("t", "t") { "ok" }], nil)
      entry = registry["t"]
      result = described_class.apply(registry, "notes", [described_class.build("t", "t", participant: :deny) { "ok" }], nil)
      expect(result).to eq({ changed: false, skipped: [] })
      expect(registry["t"]).to equal(entry)
      expect(entry.participant).to eq(:deny)
    end
  end

  describe "privilege:" do
    it "is nil unless declared, and read as a Hash field too" do
      expect(described_class.build("t", "t") { "ok" }.privilege).to be_nil
      spec = described_class.build("t", "t", privilege: "knowledge.manage") { "ok" }
      expect(spec.privilege).to eq("knowledge.manage")
      expect(spec[:privilege]).to eq("knowledge.manage")
    end

    it "refuses a name that is not <bundle>.<action> (Roles::BUNDLE_NAME's shape), at load" do
      ["knowledge", "Knowledge.manage", "a.b.c", "x.", ".y", "", :sym, "knowledge.foo bar"].each do |value|
        expect { described_class.build("t", "t", privilege: value) { "ok" } }
          .to raise_error(ArgumentError, "tool t: privilege must be <bundle>.<action> (got #{value.to_s.inspect})"), value.inspect
      end
    end

    # The pair boundary reads the entry's participant:: a tool that declares
    # a bundle privilege is kept for the owner, as participant: :deny is
    # (no role but the owner holds one: Web::Roles::BUNDLE is empty).
    it "keeps the entry's participant: :deny, and participant: :allow is as absent beside it" do
      privileged = described_class.build("t", "t", privilege: "knowledge.manage") { "ok" }
      expect(privileged.participant).to eq(:allow) # what was declared
      expect(privileged.entry_fields(nil)[:participant]).to eq(:deny) # what the boundary reads
      both = described_class.build("t", "t", privilege: "knowledge.manage", participant: :allow) { "ok" }
      expect(both.entry_fields(nil)[:participant]).to eq(:deny)
      # No privilege: what the bundle declared, as today.
      expect(described_class.build("t", "t") { "ok" }.entry_fields(nil)[:participant]).to eq(:allow)
      expect(described_class.build("t", "t", participant: :deny) { "ok" }.entry_fields(nil)[:participant]).to eq(:deny)
    end

    # Like participant:, it never reaches the prompt: swapped in place.
    it "is swapped in place by .apply, not a change" do
      registry = Samagotchi::Tools::Registry.new
      described_class.apply(registry, "notes", [described_class.build("t", "t") { "ok" }], nil)
      entry = registry["t"]
      result = described_class.apply(registry, "notes",
                                     [described_class.build("t", "t", privilege: "notes.manage") { "ok" }], nil)
      expect(result).to eq({ changed: false, skipped: [] })
      expect(registry["t"]).to equal(entry)
      expect(entry.participant).to eq(:deny)
    end
  end
end
