# frozen_string_literal: true

require "spec_helper"
require "samagotchi/running_now/services"

RSpec.describe Samagotchi::RunningNow::Services do
  it "gives a running service its bundle, its name, its pid and its time, with no stop" do
    running = [{ id: "mcp:chrome", bundle: "mcp", label: "chrome", pid: 47_100, elapsed_ms: 4_320_000 },
               { id: "mcp:npx", bundle: "mcp", label: "npx ghp_#{"a1B2" * 9}", pid: nil, elapsed_ms: 10 }]

    expect(described_class.new(services: -> { running }).jobs).to match(
      [have_attributes(id: "service:mcp:chrome", backend: :process, actor: "mcp", label: "chrome", state: :running,
                       elapsed_ms: 4_320_000, pid: 47_100, stop: false, blocks: nil),
       have_attributes(id: "service:mcp:npx", label: a_string_matching(/\Anpx (?!ghp_)/), pid: nil)]
    )
  end
end
