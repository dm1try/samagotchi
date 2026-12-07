# frozen_string_literal: true

require "spec_helper"
require "samagotchi/bridge/audience_gate"

# The core gate every audience's output passes last (docs/internals/
# audiences.md): its type list, Redact with the owner's secrets and the
# session's folder, the size caps.
RSpec.describe Samagotchi::Bridge::AudienceGate do
  def gate(cwd: nil) = described_class.new(outputs: Set["note"], secrets: -> { ["OWNER-LIT"] }, audience: "toy", cwd: cwd)

  it "shows a path in the session's folder relative, as the audience's own Redact does, and the owner's literals never" do
    event = { type: "note", text: "see /x/proj/lib/a.rb with OWNER-LIT", event_seq: 3 }
    expect(gate(cwd: "/x/proj").event(event)).to eq(type: "note", text: "see lib/a.rb with [redacted]")
    expect(gate(cwd: "/x/proj").items([{ content: "/x/proj/b.rb" }])).to eq([{ content: "b.rb" }])
    expect(gate(cwd: "/x/proj").drawing({ "t1" => { events: [{ "text" => "/x/proj" }] } }))
      .to eq("t1" => { events: [{ "text" => "." }] })
    expect(gate.event(event)).to include(text: "see /x/proj/lib/a.rb with [redacted]")
  end

  it "drops a type it doesn't list and the writer's frames" do
    expect(gate.event({ type: "other" })).to be_nil
    expect(gate.event({ type: "reset" })).to be_nil
  end
end
