# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "samagotchi/memory_bundle/installer"
require "samagotchi/memory_bundle/uninstaller"
require "samagotchi/memory_bundle/provenance"
require "samagotchi/hooks/registry"
require "samagotchi/plugin/loader"

# A bundle with a plugin (spec/fixtures/bundles/answer-note), end to end: install
# it into an isolated bundles dir, load its plugin as chi does, fire a synthetic
# :after_turn and see its line, then uninstall cleanly.
RSpec.describe "Plugin bundle E2E" do
  let(:tmpdir) { Dir.mktmpdir("plugin-bundle-e2e-") }
  let(:system_dir) { Samagotchi::MemoryPaths.system_dir }
  let(:bundles_dir) { File.join(system_dir, ".bundles") }
  let(:fixture_path) { File.expand_path("../../fixtures/bundles/answer-note", __dir__) }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  before do
    FileUtils.mkdir_p(system_dir)
  end

  after do
    FileUtils.rm_rf(tmpdir)
  end

  it "installs, loads the plugin's hook, notifies, and uninstalls cleanly" do
    installer = Samagotchi::MemoryBundle::Installer.new(source: fixture_path, name: "answer-note", scope: "system",
                                                        force: false, strict: true)
    installer.run
    expect(File.exist?(File.join(bundles_dir, "answer-note", "plugin", "plugin.rb"))).to be true
    expect(Dir.exist?(File.join(bundles_dir, "answer-note", "hooks"))).to be false
    expect(File.exist?(File.join(system_dir, "answer_note.md"))).to be true

    prov = Samagotchi::MemoryBundle::Provenance.new(name: "answer-note")
    data = prov.read
    expect(data[:hooks].to_h).to eq({})
    expect(data[:plugin]).to include(file: "plugin.rb")
    expect(data[:trust_level]).to eq("reviewed")

    registry = Samagotchi::Hooks::Registry.new
    failures = Samagotchi::Guardrails::LoadFailures.new
    loaded = Samagotchi::Plugin::Loader.load_bundle("answer-note", prov.record, Samagotchi::Plugin::Registries.new(hooks: registry),
                                                    failures: failures)
    expect([loaded, failures.list]).to eq([true, []])
    expect(registry.bundle_hook_names(:after_turn)).to eq([["answer-note", "plugin.rb", 90]])

    notices = []
    registry.runtime = Samagotchi::Hooks::Runtime.new(
      notify: ->(**kw) { notices << kw },
      ask_user: ->(_question) {},
      stop_turn: ->(**) { false }
    )
    registry.fire(:after_turn, { type: :after_turn, status: "completed",
                                 messages: [{ role: "model", content: "Fixed in JIRA-123." }] })
    expect(notices.map { |n| n[:text] }).to eq(["answer: Fixed in JIRA-123."])

    uninstaller = Samagotchi::MemoryBundle::Uninstaller.new(name: "answer-note", force: false)
    uninstaller.run
    expect(Dir.exist?(File.join(bundles_dir, "answer-note"))).to be false
    expect(uninstaller.removed_files).to include("plugin/plugin.rb")
  end
end
