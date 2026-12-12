# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"

# Plan D0: Plugin::Reload#read_version — steps 1 and 2 of a reload (the
# ReloadCheck and the bytes read once and kept), no build, before the switch.
RSpec.describe "Plugin::Reload#read_version (plan D0)" do
  let(:tmpdir) { Dir.mktmpdir("plugin-reload-read-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }
  let(:loader) { Samagotchi::Plugin::Loader }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
  end

  after { FileUtils.rm_rf(tmpdir) }

  def version(word)
    <<~RUBY
      class Plugin
        def register(chi)
          chi.command("/spikey", "spikey") { |_args, _ctx| "spikey #{word}" }
        end
      end
    RUBY
  end

  def manifest(name, source, required: false)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    plugin["required"] = true if required
    YAML.dump({ "name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin })
  end

  def install(name, source, required: false)
    src = File.join(tmpdir, "src-#{name}")
    FileUtils.mkdir_p(src)
    File.write(File.join(src, "plugin.rb"), source)
    File.write(File.join(src, "manifest.yml"), manifest(name, source, required: required))
    Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true, dev: true).run
    src
  end

  # A folder holding +source+ (a trial's, or an install's source).
  def folder(path, name, source)
    FileUtils.mkdir_p(path)
    File.write(File.join(path, "plugin.rb"), source)
    File.write(File.join(path, "manifest.yml"), manifest(name, source))
    path
  end

  def build_engine = Samagotchi::Engine.new(client: client)

  def reload(engine)
    Samagotchi::Plugin::Reload.new(
      registries: engine.plugin_registries,
      runtime: engine.plugin_runtime,
      failures: engine.instance_variable_get(:@plugin_failures),
      hook_routes: engine.instance_variable_get(:@hook_routes),
      settings: engine.instance_variable_get(:@extension_load)&.bundle_settings,
      guard_failures: engine.instance_variable_get(:@guardrail_failures),
      after_switch: ->(_name, _changed) {}
    )
  end

  def read_version(engine, bundle, from: nil) = reload(engine).read_version(bundle, from: from)

  def call(engine, bundle, **opts)
    reload(engine).call(bundle, ask: ->(_code_hash) {}, **opts)
  end

  def code_hash(source) = Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(source)}\n")

  describe "a folder with a plugin whose top-level code has a side effect" do
    it "leaves no trace: no file, no global, no class or namespace, and the bytes are the read's" do
      probe_file = File.join(tmpdir, "side-effect-written.txt")
      source = <<~RUBY.gsub("@PROBE_FILE", probe_file.inspect)
        $reload_read_probe_side_effect = "set"
        File.write(@PROBE_FILE, "written")
        class ReloadProbeDefinedNow
          def probe
            :defined
          end
        end

        class Plugin
          def register(chi)
            chi.command("/spikey", "spikey") { |_args, _ctx| "spikey side" }
          end
        end
      RUBY
      work = folder(File.join(tmpdir, "work"), "spikey", source)

      bundles_before = Samagotchi::Bundles.constants
      read = read_version(build_engine, "spikey", from: work)

      expect(read).not_to be_a(Samagotchi::Plugin::Reload::Outcome)
      expect(read.source.code_hash).to eq(code_hash(source))
      expect(File.exist?(probe_file)).to be false
      expect(defined?($reload_read_probe_side_effect)).to be_nil
      expect(Samagotchi::Bundles.constants).to eq(bundles_before)
    end
  end

  describe "an installed bundle that is unchanged" do
    it "answers :same" do
      install("spikey", version("v1"))
      engine = build_engine

      read = read_version(engine, "spikey")

      expect(read).to be_a(Samagotchi::Plugin::Reload::Outcome)
      expect(read.kind).to eq(:same)
      expect(read.code_hash).to eq(code_hash(version("v1")))

      outcome = call(engine, "spikey")
      expect(outcome).to be_a(Samagotchi::Plugin::Reload::Outcome)
      expect(outcome.kind).to eq(:same)
      expect(outcome.code_hash).to eq(read.code_hash)
    end
  end

  describe "a refusal" do
    it "comes back as an Outcome with the same kind #call gives" do
      install("guarded", version("g"), required: true)
      engine = build_engine

      read = read_version(engine, "guarded")

      expect(read).to be_a(Samagotchi::Plugin::Reload::Outcome)
      expect(read.kind).to eq(:guard)

      outcome = call(engine, "guarded")
      expect(outcome).to be_a(Samagotchi::Plugin::Reload::Outcome)
      expect(outcome.kind).to eq(read.kind)
    end

    it "names the :unknown refusal for a name that is not installed" do
      engine = build_engine

      read = read_version(engine, "spikey")

      expect(read).to be_a(Samagotchi::Plugin::Reload::Outcome)
      expect(read.kind).to eq(:unknown)

      outcome = call(engine, "spikey")
      expect(outcome).to be_a(Samagotchi::Plugin::Reload::Outcome)
      expect(outcome.kind).to eq(read.kind)
    end
  end

  describe "called alone" do
    it "keeps the bytes it read: kept, not loaded, held; the folder gone, --to loads them" do
      engine = build_engine
      work = folder(File.join(tmpdir, "work"), "spikey", version("alone"))

      read = read_version(engine, "spikey", from: work)
      hash = read.source.code_hash
      kept = engine.plugin_runtime.versions.matching("spikey", hash)
      expect(kept.size).to eq(1)
      expect(kept.first.loaded?).to be false
      expect(kept.first.files).not_to be_nil
      expect(engine.plugin_runtime.record("spikey")).to be_nil

      FileUtils.rm_rf(work)
      outcome = call(engine, "spikey", to: hash)

      expect(outcome.kind).to eq(:reloaded)
      expect(outcome.code_hash).to eq(hash)
      expect(engine.plugin_runtime.record("spikey").code_hash).to eq(hash)
    end
  end

  describe "an Engine that loads no plugins" do
    it "answers :no_plugins, as #call does" do
      bare = Samagotchi::Plugin::Reload.new(registries: nil, runtime: nil, failures: nil, hook_routes: nil, settings: nil,
                                            after_switch: ->(_name, _changed) {})
      expect(bare.read_version("spikey", from: tmpdir).kind).to eq(:no_plugins)
      expect(bare.call("spikey", ask: ->(_hash) {}).kind).to eq(:no_plugins)
    end
  end
end
