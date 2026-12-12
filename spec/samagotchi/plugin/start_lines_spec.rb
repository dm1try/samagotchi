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

  it "says the worker could not load it when it runs none" do
    described_class.note(dir, "spikey", hash_a, trial: true)
    expect(take.fetch("spikey")).to end_with("until its worker left; this worker could not load it")
  end

  it "shows no path or command from a file edited by hand, and no bundle that isn't installed" do
    File.write(path, JSON.generate("bundles" => { "spikey" => "/etc/passwd; rm -rf ~", "../x" => hash_a, "gone" => hash_a,
                                                  "other" => "#{hash_a[0, 8]}`touch x`" }))
    expect(take).to eq({})
    File.write(path, "not json")
    expect(take).to eq({})
  end
end
