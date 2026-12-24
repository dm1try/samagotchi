# frozen_string_literal: true

require "json"
require "samagotchi/testing/rspec"

# The participants bundle's audience as a participant sees it, through
# core's input filter and stages around its projector (the kit's
# bundle.audience: Testing::Audience): every probe (key blocks over chunks
# and over a turn's replies, the owner's secret, a tool's arguments and
# output) passes, and the projector's own shape (symbol keys, no owner
# event_seq).
RSpec.describe "The participants bundle's audience", :bundle do
  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:bundle) { load_bundle(bundle_dir) }
  let(:audience) { bundle.audience(:participant) }
  let(:probes) { Samagotchi::Testing::AudienceProbes }

  it "declares the participant audience, contract 1" do
    expect(audience.registration).to have_attributes(name: "participant", role: :participant)
    expect(bundle.namespace::Plugin::CONTRACT).to eq(1)
  end

  it "passes every probe" do
    expect(audience.probe).to eq([])
  end

  it "shows the viewer their own turn and the reply, a key block streamed over two chunks withheld" do
    seen = audience.sees(events: probes.key_block_chunks(audience.author).events)

    expect(seen.events.first).to include(type: :turn_started, mine: true, prompt: "show me")
    expect(seen.events.select { |event| event[:type] == :generation_chunk }.map { |event| event[:text] })
      .to eq(["Here:\n[redacted]\n", "after-key\n"])
    expect(seen.include?("KEYBODYTWO")).to be(false)
  end

  describe "its projector" do
    let(:projector) { bundle.namespace::Plugin::Projector.new }

    it "gives symbol keys all through, a symbol type, never the owner's event_seq" do
      out = projector.event({ "type" => "tool_call_started", "event_seq" => 7, "tool" => "read", "ref" => { "path" => "a.rb" } })
      expect(out).to eq([{ type: :tool_call_started, tool: "read", ref: { path: "a.rb" } }])
      expect(JSON.generate(out)).not_to include("event_seq")
    end

    it "gives a turn's items symbol-keyed all through, and its drawings as they are" do
      items = [{ "role" => "assistant", "content" => "x", "tools" => [{ "tool" => "read" }] }]
      expect(projector.turn_items(items)).to eq([{ role: "assistant", content: "x", tools: [{ tool: "read" }] }])
      drawings = { "t1" => { "events" => [], "end" => nil } }
      expect(projector.turn_drawing(drawings, nil, [])).to be(drawings)
    end
  end
end
