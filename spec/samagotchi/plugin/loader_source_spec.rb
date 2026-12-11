# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/plugin/loader"
require "samagotchi/commands/registry"
require "samagotchi/tools/registry"
require "samagotchi/hooks/registry"
require "samagotchi/memory_bundle/installer"

# Plugin::Loader reads a plugin's files once (Source): the bytes it checks
# against the record are the ones it hashes and evaluates; the code hash is
# in the plugin_loaded log record; a failed load leaves no namespace.
RSpec.describe Samagotchi::Plugin::Loader, "reading a plugin once" do
  let(:tmpdir) { Dir.mktmpdir("loader-source-") }
  let(:bundles_dir) { File.join(Samagotchi::MemoryPaths.system_dir, ".bundles") }
  let(:registries) do
    Samagotchi::Plugin::Registries.new(commands: Samagotchi::Commands::Registry.new, tools: Samagotchi::Tools::Registry.new,
                                       hooks: Samagotchi::Hooks::Registry.new, services: Samagotchi::Plugin::Services.new)
  end
  let(:part) { "module Words\n  WORD = \"v1\"\nend\n" }
  let(:plugin) do
    <<~RUBY
      class Plugin
        def register(chi)
          chi.command("/word", "the word") { |_args, _ctx| Words::WORD }
        end
      end
    RUBY
  end

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  before { FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir) }

  after { FileUtils.rm_rf(tmpdir) }

  def install(name, dev: false, plugin: self.plugin)
    src = File.join(tmpdir, "src-#{name}")
    FileUtils.mkdir_p(src)
    File.write(File.join(src, "words.rb"), part)
    File.write(File.join(src, "plugin.rb"), plugin)
    manifest = { "name" => name, "version" => "1.0.0", "files" => {},
                 "plugin" => { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(plugin)}",
                               "parts" => { "words.rb" => "sha256:#{Digest::SHA256.hexdigest(part)}" } } }
    File.write(File.join(src, "manifest.yml"), YAML.dump(manifest))
    Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true, dev: dev).run
    File.join(bundles_dir, name, "plugin")
  end

  def load(name, failures: nil)
    standing = Samagotchi::InstalledBundles.standing(name)
    described_class.load_bundle(name, standing.record, registries, failures: failures, standing: standing)
  end

  def expected_hash(files)
    Digest::SHA256.hexdigest(files.map { |name, text| "#{name} #{Digest::SHA256.hexdigest(text)}\n" }.join)
  end

  def load_namespaces(name)
    namespace = described_class.namespace_for(name)
    namespace.constants.grep(/\APluginLoad/)
  end

  it "logs the code hash, one sha256 over each file's name and sha in load order (parts, then the file)" do
    install("hashed")
    logged = nil
    allow(Samagotchi::Log).to receive(:info).and_call_original
    allow(Samagotchi::Log).to receive(:info).with(:plugins, "plugin_loaded", any_args) { |*_args, **fields| logged = fields }

    expect(load("hashed")).to be true
    expect(logged).to include(bundle: "hashed", file: "plugin.rb", commands: 1,
                              code_hash: expected_hash([["words.rb", part], ["plugin.rb", plugin]]))
  end

  it "gives a --dev install's plugin the same hash by the same rule" do
    install("dev-hashed", dev: true)
    logged = nil
    allow(Samagotchi::Log).to receive(:info).and_call_original
    allow(Samagotchi::Log).to receive(:info).with(:plugins, "plugin_loaded", any_args) { |*_args, **fields| logged = fields }

    expect(load("dev-hashed")).to be true
    expect(logged[:code_hash]).to eq(expected_hash([["words.rb", part], ["plugin.rb", plugin]]))
  end

  it "evaluates the bytes it checked, not a file changed on disk after the read" do
    dir = install("read-once")
    allow(Samagotchi::Plugin::Source).to receive(:read).and_wrap_original do |original, *args|
      original.call(*args).tap { File.write(File.join(dir, "words.rb"), "module Words\n  WORD = \"swapped\"\nend\n") }
    end

    expect(load("read-once")).to be true
    expect(registries.commands.lookup("/word").handler.call("")).to eq("v1")
  end

  it "keeps the refusal's order and words: a changed part is refused as before" do
    dir = install("edited")
    File.write(File.join(dir, "words.rb"), "module Words\n  WORD = \"edited\"\nend\n")
    failures = Samagotchi::Guardrails::LoadFailures.new

    expect(load("edited", failures: failures)).to be false
    expect(failures.list.map(&:reason))
      .to eq(["bundle edited's plugin/words.rb differs from the installed one (reinstall the bundle)"])
    expect(Samagotchi::InstalledBundles::Dir.new(name: "edited", dir: bundles_dir)
      .plugin_refusal(Samagotchi::InstalledBundles.standing("edited").record).text).to eq(failures.list.first.reason)
  end

  it "says a missing file is missing, not ENOENT" do
    dir = install("gone")
    File.delete(File.join(dir, "plugin.rb"))
    failures = Samagotchi::Guardrails::LoadFailures.new

    expect(load("gone", failures: failures)).to be false
    expect(failures.list.first.reason).to eq("bundle gone's plugin/plugin.rb is missing (reinstall the bundle)")
  end

  it "removes the namespace of a load that failed, and keeps the one of a load that worked" do
    install("ns-ok")
    expect(load("ns-ok")).to be true
    expect(load_namespaces("ns-ok").size).to eq(1)

    install("ns-broken", plugin: "class Plugin\n  def register(_chi) = raise(\"boom\")\nend\n")
    expect(load("ns-broken")).to be false
    expect(load_namespaces("ns-broken")).to be_empty
  end

  it "keeps the namespace of a plugin whose entries went in when a raise comes after" do
    install("ns-late")
    registries.loaded = ->(_record) { raise "after the commit" }

    expect(load("ns-late")).to be false
    expect(registries.commands.lookup("/word").handler.call("")).to eq("v1")
    expect(load_namespaces("ns-late").size).to eq(1)
  end

  describe ".register_file" do
    it "removes the fresh namespace it made when the file raises, never a given one" do
      file = File.join(tmpdir, "plugin.rb")
      File.write(file, "raise 'at load'\n")
      before = load_namespaces("kit")
      expect { described_class.register_file("kit", file, registries) }.to raise_error(RuntimeError, "at load")
      expect(load_namespaces("kit")).to eq(before)

      given = described_class.fresh_namespace("kit")
      expect { described_class.register_file("kit", file, registries, namespace: given) }.to raise_error(RuntimeError)
      expect(described_class.namespace_for("kit").const_get(given.name.split("::").last)).to be(given)
    end
  end

  describe ".instantiate_source" do
    it "evaluates bytes it is given, never the disk, and names the given path in an error" do
      path = File.join(tmpdir, "edited", "plugin.rb")
      kept = Samagotchi::Plugin::Source.of_texts([["plugin.rb", path, "class Plugin\n  def register(_chi) = nil\nend\n"]])
      expect(described_class.instantiate_source("kept", kept, {})).to respond_to(:register)
      expect(File.exist?(path)).to be false

      broken = Samagotchi::Plugin::Source.of_texts([["plugin.rb", path, "class Plugin\n  def register(\nend\n"]])
      expect { described_class.instantiate_source("kept", broken, {}) }
        .to raise_error(SyntaxError) { |error| expect(error.message).to include(path) }

      raising = Samagotchi::Plugin::Source.of_texts([["plugin.rb", path, "\nraise 'on line two'\n"]])
      expect { described_class.instantiate_source("kept", raising, {}) }
        .to raise_error(RuntimeError) { |error| expect(error.backtrace.first).to start_with("#{path}:2") }
    end
  end

  describe "Source.of_texts" do
    it "evaluates binary kept bytes as text, as File.read would give the file" do
      text = "class Plugin\n  WORD = \"caf\u00e9 \u2026\"\n  def register(_chi) = nil\nend\n"
      kept = Samagotchi::Plugin::Source.of_texts([["plugin.rb", File.join(tmpdir, "plugin.rb"), text.b]])
      plugin = described_class.instantiate_source("binary-kept", kept, {})

      expect(plugin.class::WORD).to eq("caf\u00e9 \u2026")
      expect(plugin.class::WORD.encoding).to eq(Encoding::UTF_8)
      expect(kept.files.first.sha).to eq(Digest::SHA256.hexdigest(text))
    end
  end

  describe "Source.read" do
    it "hashes the file's raw bytes, as the record does, even when Ruby transcodes what it reads" do
      path = File.join(tmpdir, "plugin.rb")
      File.write(path, "class Plugin\n  WORD = \"caf\u00e9\"\n  def register(_chi) = nil\nend\n")
      before = Encoding.default_internal
      silence_warnings = $VERBOSE
      $VERBOSE = nil
      Encoding.default_internal = Encoding::ISO_8859_1
      source = Samagotchi::Plugin::Source.read([["plugin.rb", path]])

      expect(source.files.first.sha).to eq(Samagotchi::InstalledBundles::FileDigest.hex(path))
      expect(source.files.first.text).to eq(File.read(path))
    ensure
      Encoding.default_internal = before
      $VERBOSE = silence_warnings
    end
  end

  describe ".remove_namespace" do
    it "drops a load's constant once and leaves nil alone" do
      namespace = described_class.fresh_namespace("drop-me")
      expect(described_class.remove_namespace(namespace)).to be true
      expect(described_class.remove_namespace(namespace)).to be false
      expect(described_class.remove_namespace(nil)).to be false
    end
  end
end
