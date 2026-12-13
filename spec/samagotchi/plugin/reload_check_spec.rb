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

  def running(counts: { hooks: 1 }, guard: false, origin: nil, no_reload: nil)
    Samagotchi::Plugin::LoadRecord.new(bundle: "b", code_hash: "ab" * 32, namespace: Module.new, counts: counts, guard: guard,
                                       origin: origin && Samagotchi::Plugin::Origin.new(kind: origin, path: "/w/b"),
                                       no_reload: no_reload)
  end

  def check(running: nil, standing: nil, **form)
    described_class.call("b", running: running, standing: standing, failures: failures, guard_failures: guard_failures, **form)
  end

  it "has no out of scope kinds and allows check-in and participants" do
    expect(described_class::OUT_OF_SCOPE).to be_empty
    [{ judgments: 1 }, { audiences: 1 }].each do |counts|
      expect(check(running: running(counts: counts), standing: standing).kind).to eq(:ok)
    end
  end

  it "allows check-in's judgment and a plugin with an audience" do
    check_in = running(counts: { judgments: 1 })
    audience = running(counts: { audiences: 1 })
    verdict = described_class.call("check-in", running: check_in, standing: standing, failures: failures, guard_failures: guard_failures)
    expect(verdict.kind).to eq(:ok)
    expect(check(running: audience, standing: standing)).to have_attributes(kind: :ok)
  end

  it "says ok for a running plugin in scope, and each kind step 1 refuses with" do
    expect(check(running: running, standing: standing)).to have_attributes(kind: :ok, start_failures: [])
    expect(check.kind).to eq(:unknown)
    expect(check(running: running, form: :installed).kind).to eq(:removed)
    unreadable = Samagotchi::InstalledBundles::Refusal.new(kind: :unreadable, text: "it doesn't read", actual: nil, expected: nil)
    expect(check(running: running, standing: standing(refusal: unreadable))).to have_attributes(kind: :refused, detail: "it doesn't read")
    expect(check(running: running, standing: standing(plugin: false)).kind).to eq(:no_plugin)
    expect(check(standing: standing, form: :from).kind).to eq(:not_at_start)
    expect(check(running: running(counts: { hooks: 1, inits: 1, peers: 0 }), standing: standing))
      .to have_attributes(kind: :ok, detail: nil)
    expect(check(running: running(counts: { hooks: 1, peers: 1 }), standing: standing).kind).to eq(:ok)
    expect(check(running: running(counts: { hooks: 1, toolkits: 1 }), standing: standing))
      .to have_attributes(kind: :ok, detail: nil)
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

  describe "a bundle not on disk (plan J1)" do
    it "lets a new folder in, and a kept version back, else nothing runs" do
      expect(check(form: :from).kind).to eq(:ok)
      expect([check(form: :back).kind, check(form: :to).kind, check(form: :out).kind, check(form: :installed).kind])
        .to eq(%i[unknown unknown unknown unknown])
      expect([check(form: :back, kept: true).kind, check(form: :to, kept: true).kind]).to eq(%i[ok ok])
    end

    it "carries the name's start failure lines on an ok, for the switch to forget" do
      failures.add(Samagotchi::Plugin::Loader.failure_label("b", "plugin.rb"), "SyntaxError", required: false)
      expect(check(form: :from)).to have_attributes(kind: :ok, start_failures: [have_attributes(reason: "SyntaxError")])
      expect(check(running: running(origin: :folder), form: :from).start_failures.size).to eq(1)
    end

    it "touches only a load from a folder, with the guard and scope checks on its record" do
      folder = running(origin: :folder)
      expect(%i[from back to out].map { |form| check(running: folder, form: form).kind }).to all(eq(:ok))
      expect(check(running: folder).kind).to eq(:ok)
      expect(check(running: folder, form: :installed).kind).to eq(:unknown)
      expect(check(running: running(origin: :folder, guard: true), form: :out).kind).to eq(:guard)
      expect(check(running: running(origin: :folder, counts: { inits: 1 }), form: :from))
        .to have_attributes(kind: :ok, detail: nil)
    end

    it "lets a plugin from the start or an install only go out (plan J2), and names --out for the other forms" do
      [running, running(origin: :start), running(origin: :installed), running(origin: :dev)].each do |run|
        expect(check(running: run, form: :out, kept: true).kind).to eq(:ok)
        expect(check(running: run, kept: true).kind).to eq(:out_only)
        %i[installed from back to].each do |form|
          expect(check(running: run, form: form, kept: true)).to have_attributes(kind: :removed, detail: :out)
        end
      end
    end

    it "leaves a guard or one out of scope from the start removed for every form, out too, saying why" do
      [[running(origin: :start, guard: true), :guard]].each do |run, why|
        [nil, :installed, :from, :back, :to, :out].each do |form|
          expect(check(running: run, form: form, kept: true)).to have_attributes(kind: :removed, detail: why)
        end
      end
    end

    it "refuses a name whose required plugin failed at the start as a guard" do
      guard_failures.add(Samagotchi::Plugin::Loader.failure_label("b", "plugin.rb"), "boom", required: true)
      expect(check(form: :from)).to have_attributes(kind: :guard, detail: :failed_at_start)
    end
  end

  describe "a bundle installed after the start (plan J2)" do
    it "lets plain /reload NAME, the state's ask and the apply line of a question in; a folder's trial waits" do
      expect([check(standing: standing).kind, check(standing: standing, form: :installed).kind]).to eq(%i[ok ok])
      expect(check(standing: standing, form: :to, kept: true).kind).to eq(:ok)
      expect(%i[from back to].map { |form| check(standing: standing, form: form).kind }).to all(eq(:not_at_start))
      expect(check(standing: standing(required: true)).kind).to eq(:guard)
    end
  end

  it "refuses --out for an installed bundle, saying whether a test version of it runs" do
    expect(check(running: running(origin: :folder), standing: standing, form: :out)).to have_attributes(kind: :out_installed, detail: :trial)
    expect(check(running: running(origin: :start), standing: standing, form: :out)).to have_attributes(kind: :out_installed, detail: nil)
    expect(check(standing: standing, form: :out).kind).to eq(:out_installed)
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

  it "declines each reload form from the running plugin's no_reload signal" do
    refusing = running(no_reload: "keep the connection")
    %i[installed from back to].each do |form|
      expect(check(running: refusing, standing: standing, form: form))
        .to have_attributes(kind: :declined, detail: "keep the connection")
    end
    expect(check(running: refusing, standing: standing)).to have_attributes(kind: :declined, detail: "keep the connection")
  end

  it "allows a test-load --out despite no_reload, and checks a guard before the signal" do
    test_load = running(origin: :folder, no_reload: "keep the connection")
    expect(check(running: test_load, form: :out)).to have_attributes(kind: :ok)
    expect(check(running: test_load, form: :from)).to have_attributes(kind: :declined, detail: "keep the connection")
    expect(check(running: running(guard: true, no_reload: "keep the connection"), standing: standing))
      .to have_attributes(kind: :guard)
  end
end
