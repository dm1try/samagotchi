# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "samagotchi/session_chips"

# chips.json: a session's bundle chips (ctx.chips), written whole, the same
# content again writing nothing.
RSpec.describe Samagotchi::SessionChips do
  let(:state_dir) { Dir.mktmpdir("session-chips-") }
  let(:changes) { [] }
  let(:store) { described_class.new("s1", state_dir: state_dir, on_change: -> { changes << :changed }) }
  let(:path) { described_class.path("s1", state_dir: state_dir) }
  let(:chip) { { "label" => "cap · $1.20 of $5.00", "state" => "ok", "dot" => false } }

  after { FileUtils.rm_rf(state_dir) }

  it "writes a bundle's chips into the session's folder, stamped, and says so once" do
    expect(store.update("cost-cap") { |mine| mine.merge("cap" => chip) }).to be true

    saved = JSON.parse(File.read(path))
    expect(saved["cost-cap"]["cap"]).to include(chip)
    expect(saved["cost-cap"]["cap"]["set_at"]).to match(/\A\d{4}-\d\d-\d\dT/)
    expect(described_class.read("s1", state_dir: state_dir)).to eq(saved)
    expect(changes).to eq([:changed])
  end

  it "writes through AtomicFile" do
    expect(Samagotchi::AtomicFile).to receive(:write).with(path, a_string_including("cost-cap")).and_call_original
    store.update("cost-cap") { |mine| mine.merge("cap" => chip) }
  end

  it "writes nothing and says nothing for the same content again" do
    store.update("cost-cap") { |mine| mine.merge("cap" => chip) }
    before = File.read(path)

    expect(Samagotchi::AtomicFile).not_to receive(:write)
    expect(store.update("cost-cap") { |mine| mine.merge("cap" => chip.dup) }).to be false
    expect(File.read(path)).to eq(before)
    expect(changes).to eq([:changed])
  end

  it "keeps an unchanged chip's stamp when another of the bundle changes" do
    store.update("b") { |mine| mine.merge("one" => chip) }
    stamp = described_class.read("s1", state_dir: state_dir)["b"]["one"]["set_at"]
    allow(Time).to receive(:now).and_return(Time.now + 120)
    store.update("b") { |mine| mine.merge("two" => chip.merge("label" => "two")) }

    saved = described_class.read("s1", state_dir: state_dir)["b"]
    expect(saved["one"]["set_at"]).to eq(stamp)
    expect(saved["two"]["set_at"]).not_to eq(stamp)
  end

  it "keeps the other bundles' chips" do
    store.update("a") { |mine| mine.merge("x" => chip) }
    store.update("b") { |mine| mine.merge("y" => chip) }
    store.update("a") { |mine| mine.except("x") }

    expect(described_class.read("s1", state_dir: state_dir).keys).to eq(["b"])
  end

  it "removes the file with the last chip, and a remove of none makes no folder" do
    store.update("a") { |mine| mine.merge("x" => chip) }
    expect(store.update("a") { |mine| mine.except("x") }).to be true
    expect(File.exist?(path)).to be false

    FileUtils.rm_rf(File.dirname(path))
    expect(store.update("a") { |mine| mine.except("x") }).to be false
    expect(Dir.exist?(File.dirname(path))).to be false
    expect(changes).to eq(%i[changed changed])
  end

  it "reads a missing or broken file as none" do
    expect(described_class.read("s1", state_dir: state_dir)).to eq({})
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "not json")
    expect(described_class.read("s1", state_dir: state_dir)).to eq({})
    File.write(path, JSON.generate("a" => [1], "b" => { "x" => 1 }, "c" => { "y" => {} }))
    expect(described_class.read("s1", state_dir: state_dir)).to eq("c" => { "y" => {} })
  end

  it "writes nothing when the block raises" do
    expect { store.update("a") { raise ArgumentError, "bad" } }.to raise_error(ArgumentError, "bad")
    expect(File.exist?(path)).to be false
    expect(changes).to be_empty
  end

  describe Samagotchi::SessionChips::Memory do
    it "keeps chips as the file store does, counting writes" do
      memory = described_class.new
      memory.update("a") { |mine| mine.merge("x" => chip) }
      memory.update("a") { |mine| mine.merge("x" => chip) }
      expect(memory.all["a"]["x"]).to include(chip)
      expect(memory.writes).to eq(1)
    end
  end
end
