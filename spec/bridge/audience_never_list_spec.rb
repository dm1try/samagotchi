# frozen_string_literal: true

require "spec_helper"
require "json"
require "samagotchi/bridge/audience_never_list"
require "samagotchi/participant_turns"
require_relative "../support/participant_stream_session"
require_relative "../support/participant_chain"

# Core's never-list (docs/internals/audiences.md, The core stages): the
# owner-only fields no audience gets, whatever its projector put them in.
RSpec.describe Samagotchi::Bridge::AudienceNeverList do
  subject(:never) { described_class.new(audience: "toy") }

  it "takes an owner-only field out at any depth, by its exact name, and keeps the rest" do
    value = { type: "turn_started", cost: 1.2, "model" => "m", prompt: "go",
              parts: [{ "kind" => "tool", "arguments" => "rm -rf", "tool" => "read" }],
              usage: { estimated_pct: 3, "total_tokens" => 9, estimated_used_tokens: 5 } }
    expect(never.strip(value)).to eq(type: "turn_started", prompt: "go", parts: [{ "kind" => "tool", "tool" => "read" }],
                                     usage: { estimated_pct: 3, estimated_used_tokens: 5 })
  end

  it "notes each field it takes once, never what it held" do
    allow(Samagotchi::Log).to receive(:warn)
    2.times { never.strip({ thinking: "SECRET-THOUGHT", cost_usd: 1 }) }
    expect(Samagotchi::Log).to have_received(:warn).with(:bridge, "audience_owner_field_stripped", audience: "toy", field: "thinking").once
    expect(Samagotchi::Log).to have_received(:warn).with(:bridge, "audience_owner_field_stripped", audience: "toy", field: "cost_usd").once
  end

  # The participant's own output never holds one: the list costs it nothing.
  it "takes nothing from the recorded session's stream or turns as a participant gets them" do
    session = ParticipantStreamSession.build
    viewer = ParticipantStreamSession.viewer
    chain = ParticipantChain.new(viewer)
    events = session[:events].flat_map { |event| chain.event(event) }
    shown = Samagotchi::ParticipantTurns.display(session[:messages], cwd: ParticipantStreamSession::CWD)
    items = ParticipantChain.new(viewer).turn_items(shown)
    keys = ->(value) { value.is_a?(Hash) ? value.keys.map(&:to_s) + value.values.flat_map(&keys) : Array(value).grep(Hash).flat_map(&keys) }
    expect(events).not_to be_empty
    expect(keys.call(events + items) & described_class::KEYS.to_a).to eq([])
  end
end
