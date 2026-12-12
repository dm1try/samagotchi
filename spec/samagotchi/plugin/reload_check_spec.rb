# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin/reload_check"
require "samagotchi/plugin/loader"
require "samagotchi/guardrails/load_failures"
require "samagotchi/installed_bundles"

RSpec.describe Samagotchi::Plugin::ReloadCheck do
  let(:failures) { Samagotchi::Guardrails::LoadFailures.new }
  let(:guard_failures) { Samagotchi::Guardrails::LoadFailures.new }

  def standing(plugin: true, required: false, refusal: nil)
    manifest = instance_double(Samagotchi::InstalledBundles::Manifest, plugin_required: required)
    record = instance_double(Samagotchi::InstalledBundles::Record, plugin: plugin ? Object.new : nil, manifest: manifest)
    Samagotchi::InstalledBundles::Standing.new(name: "b", record: record, refusal: refusal)
  end

  def running(counts: { hooks: 1 }, guard: false)
    Samagotchi::Plugin::LoadRecord.new(bundle: "b", code_hash: "ab" * 32, namespace: Module.new, counts: counts, guard: guard)
  end

  def check(running: nil, standing: nil)
    described_class.call("b", running: running, standing: standing, failures: failures, guard_failures: guard_failures)
  end

  it "says ok for a running plugin in scope, and each kind step 1 refuses with" do
    expect(check(running: running, standing: standing)).to have_attributes(kind: :ok, start_failures: [])
    expect(check.kind).to eq(:unknown)
    expect(check(running: running).kind).to eq(:removed)
    unreadable = Samagotchi::InstalledBundles::Refusal.new(kind: :unreadable, text: "it doesn't read", actual: nil, expected: nil)
    expect(check(running: running, standing: standing(refusal: unreadable))).to have_attributes(kind: :refused, detail: "it doesn't read")
    expect(check(running: running, standing: standing(plugin: false)).kind).to eq(:no_plugin)
    expect(check(standing: standing).kind).to eq(:not_at_start)
    expect(check(running: running(counts: { hooks: 1, services: 1, peers: 0 }), standing: standing))
      .to have_attributes(kind: :out_of_scope, detail: [:services])
    expect(check(running: running(guard: true), standing: standing).kind).to eq(:guard)
    expect(check(running: running, standing: standing(required: true)).kind).to eq(:guard)
  end

  it "refuses chi's own names first, installed, running or neither" do
    %w[core index].each do |name|
      [[nil, nil], [running, standing]].each do |run, stand|
        verdict = described_class.call(name, running: run, standing: stand, failures: failures, guard_failures: guard_failures)
        expect(verdict.kind).to eq(:reserved)
      end
    end
  end

  it "finds the bundle's own lines by the loader's label, never another bundle's" do
    failures.add(Samagotchi::Plugin::Loader.failure_label("b", "plugin.rb"), "SyntaxError", required: false)
    failures.add(Samagotchi::Plugin::Loader.failure_label("bb", "plugin.rb"), "x", required: false)
    failures.add("hook b (bundle b)", "x", required: false)

    expect(described_class.failure_lines(failures, "b").map(&:what)).to eq(["plugin plugin.rb (bundle b)"])
    expect(check(standing: standing)).to have_attributes(kind: :ok, start_failures: [have_attributes(reason: "SyntaxError")])
    expect(described_class.failure_lines(nil, "b")).to eq([])
  end

  it "answers a required plugin that failed at the start as a guard" do
    guard_failures.add(Samagotchi::Plugin::Loader.failure_label("b", "plugin.rb"), "boom", required: true)
    expect(check(standing: standing)).to have_attributes(kind: :guard, detail: :failed_at_start)
  end
end
