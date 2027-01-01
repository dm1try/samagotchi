# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "tmpdir"

require "samagotchi/forwarded_turn"

# Which session and turn a turn passed its user's message on to.
RSpec.describe Samagotchi::ForwardedTurn do
  around do |example|
    Dir.mktmpdir("forwarded-turn") do |tmp|
      @dir = File.join(File.realpath(tmp), "hub")
      example.run
    end
  end

  let(:dir) { @dir }
  let(:shop) { "22222222-2222-4222-8222-222222222222" }
  let(:garden) { "33333333-3333-4333-8333-333333333333" }
  let(:at) { Time.utc(2027, 1, 1, 10, 31) }

  def path(turn = "t1") = File.join(dir, "input", "forwarded", turn)
  def record(turn = "t1", to: shop, to_turn: "s1") = described_class.record(dir, turn, to: to, to_turn: to_turn, at: at)

  def write(content, turn = "t1")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path(turn), content)
  end

  it "keeps the target, its turn and when under the forwarding turn's id, readable by the owner only" do
    record

    expect(JSON.parse(File.read(path))).to eq("to" => [{ "session" => shop, "turn" => "s1", "at" => "2027-01-01T10:31:00.000Z" }])
    expect(File.stat(path).mode & 0o777).to eq(0o600)
    expect(described_class.followable(dir, "t1")).to have_attributes(session: shop, turn: "s1")
    expect(described_class.followable(dir, "t2")).to be_nil
  end

  it "follows one message with a known turn only: not two, nor one that may not have arrived" do
    record(to_turn: nil)
    expect(described_class.entries(dir, "t1").map(&:session)).to eq([shop])
    expect(described_class.followable(dir, "t1")).to be_nil

    record("t2")
    record("t2", to: garden, to_turn: "g1")
    expect(described_class.entries(dir, "t2").map(&:turn)).to eq(%w[s1 g1])
    expect(described_class.followable(dir, "t2")).to be_nil
  end

  it "loses no entry when two are written at once" do
    threads = Array.new(8) { |n| Thread.new { record(to_turn: "s#{n}") } }
    threads.each { |thread| join!(thread, "a writer") }

    expect(described_class.entries(dir, "t1").map(&:turn)).to match_array(Array.new(8) { |n| "s#{n}" })
  end

  it "keeps nothing for a turn without an id, or with one that can't name a file" do
    [nil, "", "../../etc", "a/b", "x" * 65].each do |turn|
      record(turn)
      expect(described_class.entries(dir, turn)).to eq([])
    end
    expect(Dir.exist?(dir)).to be(false)
  end

  it "reads nothing from a corrupt or foreign record" do
    at = "2027-01-01T10:31:00.000Z"
    ["{not json", "[1]", "{}", JSON.generate(to: shop), JSON.generate(to: [shop]), JSON.generate(to: []),
     JSON.generate(to: [{ session: "../etc", turn: "s1", at: at }]), JSON.generate(to: [{ session: shop, turn: "../s1", at: at }]),
     JSON.generate(to: [{ session: 5, turn: "s1" }]), JSON.generate(to: [{ session: shop, turn: 5 }])].each do |content|
      write(content)
      expect(described_class.followable(dir, "t1")).to be_nil, content
    end
  end

  it "never fails the forward: a write that can't happen is logged" do
    allow(Samagotchi::AtomicFile).to receive(:write).and_raise(Errno::EACCES)
    expect(Samagotchi::Log).to receive(:warn).with(:turn, "forwarded_turn_write_failed", hash_including(:msg))
    expect { record }.not_to raise_error
  end

  it "drops a record past the tombstones' age" do
    record
    record("t2")
    old = Time.now - Samagotchi::SessionInbox::TOMBSTONE_MAX_AGE - 60
    File.utime(old, old, path)

    expect(described_class.prune(dir)).to eq(1)
    expect([File.exist?(path), File.exist?(path("t2"))]).to eq([false, true])
  end
end
