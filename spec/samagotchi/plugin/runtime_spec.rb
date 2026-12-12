# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "samagotchi/plugin/runtime"
require "samagotchi/guardrails/load_failures"

# Plugin::Runtime alone (no Engine): what runs, the pending load, the
# start lines, the one switch mutex.
RSpec.describe Samagotchi::Plugin::Runtime do
  subject(:runtime) { described_class.new(failures: failures, guard_failures: Samagotchi::Guardrails::LoadFailures.new) }

  let(:failures) { Samagotchi::Guardrails::LoadFailures.new }

  def source(text = "class Plugin; end\n")
    Samagotchi::Plugin::Source.of_texts([["plugin.rb", "/x/plugin.rb", text]])
  end

  def record(bundle, namespace = Module.new, text: "class Plugin; end\n")
    src = source(text)
    Samagotchi::Plugin::LoadRecord.new(bundle: bundle, code_hash: src.code_hash, namespace: namespace, counts: { hooks: 1 },
                                       guard: false, source: src, origin: Samagotchi::Plugin::Origin.new(kind: :start))
  end

  it "keeps a load's record and makes its version the running one" do
    loaded = record("b")
    runtime.loaded(loaded)

    expect(runtime.record(:b)).to equal(loaded)
    expect(runtime.versions.running("b").code_hash).to eq(loaded.code_hash)
    expect(runtime.record("other")).to be_nil
  end

  it "logs a version it could not keep and still keeps the record" do
    allow(runtime.versions).to receive(:ran).and_raise(RuntimeError, "keep broke")
    allow(Samagotchi::Log).to receive(:warn)
    runtime.loaded(loaded = record("b"))

    expect(runtime.record("b")).to equal(loaded)
    expect(Samagotchi::Log).to have_received(:warn).with(:plugins, "plugin_version_keep_failed", hash_including(bundle: "b"))
  end

  it "says which load runs: no record runs, the record's, and the pending one until it clears" do
    old = Module.new
    fresh = Module.new
    expect(runtime.runs?("b", old)).to be true

    runtime.loaded(record("b", old))
    expect([runtime.runs?("b", old), runtime.runs?("b", fresh)]).to eq([true, false])

    runtime.pending("b", fresh)
    expect([runtime.pending_load("b"), runtime.runs?("b", fresh)]).to eq([fresh, true])
    runtime.pending("b", nil)
    expect([runtime.pending_load("b"), runtime.runs?("b", fresh)]).to eq([nil, false])
  end

  it "takes the start lines once, says them, and drops one bundle's at its switch" do
    dir = Dir.mktmpdir("runtime-start-")
    File.write(File.join(dir, Samagotchi::Plugin::StartLines::FILE), JSON.generate("bundles" => { "b" => "ab" * 32, "c" => "cd" * 32 }))
    allow(Samagotchi::InstalledBundles).to receive(:standing).and_return(Struct.new(:record).new(Struct.new(:plugin).new(true)))

    text = runtime.take_start_lines(dir)
    expect(text).to eq("b ran another version (abababab) until its worker left; this worker could not load it; " \
                       "c ran another version (cdcdcdcd) until its worker left; this worker could not load it")
    expect(File.exist?(File.join(dir, Samagotchi::Plugin::StartLines::FILE))).to be false
    expect(runtime.start_text).to eq(text)
    expect(runtime.drop_start_line("b")).to start_with("b ran another version")
    expect(runtime.drop_start_line("b")).to be_nil
    expect(runtime.start_text).to start_with("c ran another version")
    expect(runtime.take_start_lines(dir)).to be_nil
  ensure
    FileUtils.rm_rf(dir)
  end

  it "takes no mutex for the lock-free readers while a switch holds it" do
    runtime.loaded(record("b"))
    runtime.switching do
      reader = Thread.new { [runtime.record("b"), runtime.runs?("b", Module.new), runtime.start_text, runtime.pending_load("b")] } # thread-ok: joined here
      expect(join!(reader, "the lock-free reader", timeout: 2).value.first).to be(runtime.record("b"))
    end
  end
end
