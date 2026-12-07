# frozen_string_literal: true

require "spec_helper"
require "json"
require "samagotchi/bridge/audience_gate"
require "samagotchi/bridge/audience_pipeline"
require_relative "../support/toy_audience"

# Core's stages around whatever projector is registered
# (docs/internals/audiences.md, The core stages), with the toy's projector,
# which passes the owner's events and messages through as they are: the
# text guard and the gate are core's, so what the toy lets through still
# loses a private key block, a secret split over chunks and a host path.
RSpec.describe Samagotchi::Bridge::AudiencePipeline do
  let(:registration) { ToyAudience.registration(secrets: -> { [ToyAudience::SECRET] }).with(cwd: "/x/proj") }
  let(:gate) do
    Samagotchi::Bridge::AudienceGate.new(outputs: registration.outputs, secrets: registration.secrets, audience: "toy",
                                         cwd: registration.cwd)
  end
  let(:pipeline) { described_class.for(registration, "v1", gate: gate) }

  def feed(*events) = events.flat_map { |event| pipeline.event(JSON.parse(JSON.generate(event))) }

  def text(out) = out.select { |e| e[:type] == "generation_chunk" }.sum("") { |e| e[:text] }

  it "withholds a private key block the projector passed on, split over chunks, and redacts a secret split over two" do
    out = feed({ type: "turn_started", turn_id: "t1" },
               { type: "generation_chunk", text: "Here:\n-----BEGIN OPENSSH PRIVATE KEY-----\nb3Bl" },
               { type: "generation_chunk", text: "bnNz\nAAAA\n-----END OPENSSH PRIVATE KEY-----\nafter ghp_ABCDEFGHIJ" },
               { type: "generation_chunk", text: "KLMNOPQRSTUVWXYZ0123 in /x/proj/a.rb\n" },
               { type: "turn_completed", turn_id: "t1" })
    expect(text(out)).to eq("Here:\n[redacted]\nafter [redacted] in a.rb\n")
    expect(JSON.generate(out)).not_to include("b3Bl", "bnNz", "AAAA")
    expect(out.map { |e| e[:type] }).to eq(%w[turn_started generation_chunk generation_chunk turn_completed])
  end

  it "withholds every chunk until a turn boundary when it joins blind" do
    expect(feed({ type: "generation_chunk", text: "AAAA\n-----END OPENSSH PRIVATE KEY-----\n" })).to eq([])
    expect(text(feed({ type: "turn_completed", turn_id: "t1" }, { type: "turn_started", turn_id: "t2" },
                     { type: "generation_chunk", text: "hello\n" }))).to eq("hello\n")
  end

  it "withholds a private key block split over a turn's two items the projector passed on" do
    items = pipeline.turn_items([{ role: "user", content: "key?" },
                                 { role: "assistant", content: "Here:\n-----BEGIN RSA PRIVATE KEY-----\nQUJD" },
                                 { role: "assistant", content: "REUSD\n-----END RSA PRIVATE KEY-----\ndone /x/proj/b" }])
    expect(items.map { |item| item[:content] }).to eq(["key?", "Here:\n[redacted]\n", "done b"])
  end

  it "withholds a private key block split over a drawing's chunks the projector passed on" do
    drawer = Class.new(ToyAudience::Projector) do
      def turn_drawing(_messages, _range, _items)
        { "t1" => { events: [{ "type" => "generation_chunk", "text" => "Here:\n-----BEGIN RSA PRIV" },
                             { "type" => "tool_call_started" },
                             { "type" => "generation_chunk", "text" => "ATE KEY-----\nQUJD\n-----END RSA PRIVATE KEY-----\ndone" },
                             { "type" => "generation_chunk", "text" => "QUJD\n" }, { "type" => "turn_completed" }],
                    end: { "type" => "turn_completed" } } }
      end
    end
    drawing = described_class.for(registration.with(projector: ->(_viewer) { drawer.new }), "v1", gate: gate)
                             .turn_drawing([], nil, [])
    events = drawing["t1"][:events]
    expect(events.select { |e| e["type"] == "generation_chunk" }.sum("") { |e| e["text"] }).to eq("Here:\n-----BEGIN RSA PRIV[redacted]\ndoneQUJD\n")
    expect(events.map { |e| e["type"] }).to eq(%w[generation_chunk tool_call_started generation_chunk generation_chunk turn_completed])
  end

  it "takes an owner-only field out of a seed, and its secrets" do
    seeding = described_class.for(registration.with(seed: ->(_viewer, owner) { owner }), "v1", gate: gate)
    expect(seeding.seed({ status: "running", model: "OWNER-MODEL", note: "#{ToyAudience::SECRET} in /x/proj/c" }))
      .to eq(status: "running", note: "[redacted] in c")
  end
end
