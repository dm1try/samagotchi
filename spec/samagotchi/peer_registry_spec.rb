# frozen_string_literal: true

require "spec_helper"
require "samagotchi/peer_registry"

RSpec.describe Samagotchi::PeerRegistry do
  it "swaps a bundle's names atomically, restores them, and advances generation only on changes" do
    registry = described_class.new
    registry.declare("kept", bundle: "peers")
    generation = registry.generation

    expect(registry.swap_bundle("peers", %w[kept added])).to eq(["kept"])
    expect(registry.names).to contain_exactly("kept", "added")
    expect(registry.generation).to eq(generation + 1)

    registry.swap_bundle("peers", %w[kept added])
    expect(registry.generation).to eq(generation + 1)

    expect(registry.restore_bundle("peers", ["kept"])).to eq(%w[kept added])
    expect(registry.names).to eq(["kept"])
    expect(registry.generation).to eq(generation + 2)
  end

  it "does not change names or generation when another bundle owns a requested name" do
    registry = described_class.new
    registry.declare("taken", bundle: "other")
    before = registry.generation

    expect { registry.swap_bundle("peers", %w[kept taken]) }
      .to raise_error(ArgumentError, "peer taken is already declared (other)")
    expect(registry.names).to eq(["taken"])
    expect(registry.generation).to eq(before)
  end

  it "never exposes a kept name as undeclared while swapping" do
    registry = described_class.new
    registry.declare("kept", bundle: "peers")
    stop = Queue.new
    started = Queue.new
    missing = Queue.new
    reader = Samagotchi::BackgroundThread.start("peer-registry-reader", area: :worker, kind: :one_shot) do
      started << true
      until stop.length.positive?
        missing << true unless registry.declared?("kept")
        Thread.pass
      end
    end

    SpecWaiting.pop!(started, "peer registry reader to start")
    begin
      1_000.times do
        registry.swap_bundle("peers", %w[kept other])
        registry.swap_bundle("peers", ["kept"])
        Thread.pass
      end
    ensure
      stop << true
      SpecWaiting.join!(reader, "peer registry reader")
    end

    expect(missing).to be_empty
  end
end
