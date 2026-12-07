# frozen_string_literal: true

require "spec_helper"
require "samagotchi/bridge"
require "samagotchi/session_observer"

RSpec.describe Samagotchi::Bridge::AudienceFeed do
  let(:session) { Struct.new(:messages).new([{ role: "user", content: "a" }]) }
  let(:log) { Samagotchi::SessionObserver.new }

  def feed(interest: Set["turn_completed", "generation_chunk"], capacity: 8)
    described_class.new(interest: interest, messages: -> { session.messages }, capacity: capacity)
  end

  it "takes only the types it is interested in" do
    f = feed
    f.call({ type: :generation_chunk, text: "x" })
    f.call({ type: :card, text: "y" })
    expect(f.empty?).to be(false)
    expect(f.pop(0).event[:type]).to eq(:generation_chunk)
    expect(f.empty?).to be(true)
    expect(f.pop(0)).to be_nil
  end

  # The messages are replace-only (Bridge::ENGINE_CALLS :session): the
  # item holds the very array the end event saw, so an in-place change
  # elsewhere would show here.
  it "carries the session's messages the end event saw, the array itself, not a copy" do
    f = feed
    log.subscribe(observer: f)
    seen = nil
    log.synchronize do
      session.messages = session.messages + [{ role: "assistant", content: "b" }]
      seen = session.messages
      log.notify(type: :turn_completed, kept_from: 0, kept_to: 2)
    end
    session.messages = [] # the next turn replaces them

    item = f.pop(0)
    expect(item.messages).to equal(seen)
    expect(item.messages.size).to eq(2)
    expect(f.pop(0)).to be_nil
  end

  it "keeps its gap flag after an overflow until #reset!, however the queue drains" do
    f = feed(interest: :all, capacity: 2)
    3.times { |i| f.call({ type: :x, n: i }) }
    expect(f.gap?).to be(true)
    2.times { f.pop(0) }
    f.call({ type: :x, n: 9 })
    expect(f.gap?).to be(true)
    expect(f.counts).to eq(accepted: 4, dropped: 1)

    f.reset!
    expect([f.gap?, f.pop(0)]).to eq([false, nil])
  end

  it "never raises into the turn" do
    broken = described_class.new(interest: :all, messages: -> { raise "no session" })
    expect { broken.call({ type: :turn_completed }) }.not_to raise_error
  end
end
