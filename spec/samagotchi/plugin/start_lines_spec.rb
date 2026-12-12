# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "samagotchi/plugin/start_lines"

RSpec.describe Samagotchi::Plugin::StartLines do
  let(:dir) { Dir.mktmpdir("start-lines-") }
  let(:path) { File.join(dir, described_class::FILE) }
  let(:hash_a) { "a" * 64 }
  let(:hash_b) { "b" * 64 }

  after { FileUtils.rm_rf(dir) }

  def take(running: {}, installed: %w[spikey other])
    described_class.take_left(dir, running: ->(name) { running[name] }, installed: ->(name) { installed.include?(name) })
                   .transform_values(&:line)
  end

  it "keeps a tried bundle's hash, drops it after a plain switch, and removes the file when it names none" do
    allow(described_class).to receive(:installed?).and_return(true) # trials of installed bundles: no "tests"
    described_class.note(dir, "spikey", hash_a, trial: true)
    described_class.note(dir, "other", hash_b, trial: true)
    expect(JSON.parse(File.read(path))).to eq("bundles" => { "spikey" => hash_a, "other" => hash_b })

    described_class.note(dir, "spikey", hash_b, trial: false)
    expect(JSON.parse(File.read(path))).to eq("bundles" => { "other" => hash_b })
    described_class.note(dir, "other", hash_a, trial: false)
    expect(File.exist?(path)).to be false
  end

  it "says one line per bundle this worker runs another hash of, nothing for the very hash, and removes the file" do
    described_class.note(dir, "spikey", hash_a, trial: true)
    described_class.note(dir, "other", hash_b, trial: true)

    lines = take(running: { "spikey" => hash_b, "other" => hash_b })

    expect(lines).to eq("spikey" => "spikey ran another version (aaaaaaaa) until its worker left; this worker runs the installed one (bbbbbbbb)")
    expect(File.exist?(path)).to be false
    expect(take).to eq({})
  end

  it "says a test bundle's line for a name that is not installed, with the hash it ran" do
    described_class.note(dir, "probe", hash_b, trial: true)
    expect(take(installed: [])).to eq("probe" => "probe (a test bundle, bbbbbbbb) ran until its worker left; it is not loaded now")
    expect(File.exist?(path)).to be false
  end

  it "keeps the newest 20 test bundles' names, saying once which it dropped" do
    allow(Samagotchi::Log).to receive(:info).and_call_original
    22.times { |i| described_class.note(dir, "t#{i}", hash_a, trial: true) }
    described_class.note(dir, "t5", hash_b, trial: true) # tried again: the newest

    kept = JSON.parse(File.read(path))["bundles"]
    expect(kept.keys).to eq([*((2..21).map { |i| "t#{i}" } - ["t5"]), "t5"])
    expect(Samagotchi::Log).to have_received(:info).with(:plugins, "plugin_trials_capped", kept: 20, dropped: ["t0"]).once
    expect(Samagotchi::Log).to have_received(:info).with(:plugins, "plugin_trials_capped", kept: 20, dropped: ["t1"]).once
    expect(Samagotchi::Log).to have_received(:info).with(:plugins, "plugin_trials_capped", any_args).twice
  end

  it "says at most 20 test bundles' lines from a file edited by hand, the last ones, and every installed one" do
    names = (0...30).to_h { |i| ["t#{i}", hash_a] }
    File.write(path, JSON.generate("bundles" => { "spikey" => hash_a, **names }))
    lines = take(running: { "spikey" => hash_b })
    expect(lines.keys).to eq(["spikey", *(10...30).map { |i| "t#{i}" }])
  end

  it "words a trial whose bundle was uninstalled before its worker left as a trial, an older chi's file too" do
    allow(described_class).to receive(:installed?).and_return(true)
    described_class.note(dir, "spikey", hash_a, trial: true)
    described_class.note(dir, "probe", hash_b, trial: true)
    allow(described_class).to receive(:installed?).with("probe").and_return(false)
    described_class.note(dir, "probe", hash_b, trial: true)
    expect(JSON.parse(File.read(path))["tests"]).to eq(["probe"])

    expect(take(installed: [])).to eq(
      "spikey" => "spikey ran another version (aaaaaaaa) until its worker left; it was uninstalled since and is not loaded now",
      "probe" => "probe (a test bundle, bbbbbbbb) ran until its worker left; it is not loaded now"
    )
  end

  it "says the worker could not load it when it runs none" do
    described_class.note(dir, "spikey", hash_a, trial: true)
    expect(take.fetch("spikey")).to end_with("until its worker left; this worker could not load it")
  end

  it "shows no path or command from a file edited by hand; a name not installed gets a fixed line" do
    File.write(path, JSON.generate("bundles" => { "spikey" => "/etc/passwd; rm -rf ~", "../x" => hash_a, "gone" => hash_a,
                                                  "other" => "#{hash_a[0, 8]}`touch x`", "gone2" => "x; rm -rf ~",
                                                  "left" => hash_b },
                                   "tests" => ["gone", "/etc/passwd", 7]))
    # Plan J1: a test bundle's worker left; a trial's bundle uninstalled since (the name and the hash only, both
    # checked by their shapes).
    expect(take).to eq("gone" => "gone (a test bundle, aaaaaaaa) ran until its worker left; it is not loaded now",
                       "left" => "left ran another version (bbbbbbbb) until its worker left; it was uninstalled since " \
                                 "and is not loaded now")
    File.write(path, "not json")
    expect(take).to eq({})
  end
end
