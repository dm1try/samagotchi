# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/plugin/swap"
require "samagotchi/memory_bundle/installer"

# Hot reload A1 in a real Engine: the per-bundle load record, and a plugin
# switched 50 times through the Engine's own registries (the tool index
# declared, the tools published) leaves no class of an old load.
RSpec.describe "Plugin reload groundwork in an Engine" do
  let(:tmpdir) { Dir.mktmpdir("reload-groundwork-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }
  let(:loader) { Samagotchi::Plugin::Loader }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
  end

  after { FileUtils.rm_rf(tmpdir) }

  # Version +n+ of a plugin with a command, a hook, a tool (a second
  # parameter in its schema on some versions) and a helper class of its own.
  def version(n, wide: false)
    params = wide ? "{ text: { type: 'string' }, loud: { type: 'boolean' } }" : "{ text: { type: 'string' } }"
    <<~RUBY
      class Helper
        def self.word = "v#{n}"
      end

      class Plugin
        def register(chi)
          chi.command("/spikey", "spikey") { |_args, _ctx| "spikey \#{Helper.word}" }
          chi.tool("spikey_ping", "ping", params: #{params}) { |_args, _ctx| "pong \#{Helper.word}" }
          chi.on(:before_turn) { |event| (event[:marks] ||= []) << Helper.word }
        end
      end
    RUBY
  end

  def install(name, source, required: false, dev: false)
    src = File.join(tmpdir, "src-#{name}")
    FileUtils.mkdir_p(src)
    File.write(File.join(src, "plugin.rb"), source)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    plugin["required"] = true if required
    File.write(File.join(src, "manifest.yml"), YAML.dump("name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin))
    Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true, dev: dev).run
    src
  end

  def engine = Samagotchi::Engine.new(client: client)

  def fire_before_turn(engine)
    event = {}
    engine.instance_variable_get(:@hooks).fire(:before_turn, event)
    event[:marks]
  end

  describe "the per-bundle load record" do
    it "keeps the code hash, the load's namespace, its counts and the guard mark" do
      install("spikey", version(1))
      record = engine.plugin_load("spikey")

      expect(record.code_hash).to eq(Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(version(1))}\n"))
      expect(record.namespace.name).to match(/\ASamagotchi::Bundles::B_spikey_\h{4}::PluginLoad\d+\z/)
      expect(record.namespace.const_get(:Plugin)).to be_a(Class)
      expect(record.counts).to include(commands: 1, tools: 1, hooks: 1, services: 0)
      expect(record.guard).to be false
    end

    it "marks a required plugin a guard" do
      install("guarded", version(1), required: true)
      expect(engine.plugin_load("guarded").guard).to be true
    end

    it "has no record for a plugin that failed, and keeps the registries for a later build" do
      install("broken", "class Plugin\n  def register(_chi) = raise('boom')\nend\n")
      built = engine
      expect(built.plugin_load("broken")).to be_nil
      expect(built.plugin_registries.commands).to be(built.instance_variable_get(:@command_registry))
    end
  end

  describe "forgetting a bundle's lines" do
    it "drops one bundle's hook failure lines, so its next failure tells again" do
      routes = engine.instance_variable_get(:@hook_routes)
      allow(routes).to receive(:guardrail_notify)
      routes.plugin_hook_failed("plugin.rb (bundle spikey) before_turn hook", "RuntimeError: v5")
      routes.plugin_hook_failed("plugin.rb (bundle other) before_turn hook", "RuntimeError: x")
      routes.plugin_hook_failed("plugin.rb (bundle spikey) before_turn hook", "RuntimeError: v6")
      expect(routes).to have_received(:guardrail_notify).twice

      routes.forget_bundle_failures("spikey")
      expect(routes.hook_failures_message).not_to include("bundle spikey")
      routes.plugin_hook_failed("plugin.rb (bundle spikey) before_turn hook", "RuntimeError: v6")
      expect(routes).to have_received(:guardrail_notify).thrice
    end

    it "drops one plugin's load failure line" do
      install("broken", "class Plugin\n  def register(_chi) = raise('boom')\nend\n")
      install("other", "class Plugin\n  def register(_chi) = raise('boom')\nend\n")
      failures = engine.plugin_failures

      failures.forget(loader.failure_label("broken", "plugin.rb"))
      expect(failures.list.map(&:what)).to eq(["plugin plugin.rb (bundle other)"])
    end
  end

  describe "50 switches in one Engine" do
    def gc = 4.times { ObjectSpace.garbage_collect(full_mark: true, immediate_sweep: true) }

    # By Module#name itself: a spec double may answer #name otherwise.
    def load_classes(prefix)
      name = Module.instance_method(:name)
      ObjectSpace.each_object(Module).count { |mod| name.bind_call(mod)&.start_with?(prefix) }
    end

    # Build version +n+ from disk in a fresh namespace, switch to it through
    # the Engine's registries, publish the tools, drop the old namespace.
    def switch(engine, name, src, n)
      text = version(n, wide: (n % 3).zero?)
      File.write(File.join(src, "plugin.rb"), text)
      registries = engine.plugin_registries
      installed = Samagotchi::InstalledBundles::Dir.new(name: name)
      source = Samagotchi::Plugin::Source.read(installed.plugin_files)
      namespace = loader.fresh_namespace(name)
      api = loader.build(name, source, registries, settings: {}, namespace: namespace, reload: true)
      result = Samagotchi::Plugin::Swap.call(registries, bundle: name, api: api)
      engine.prompt_changed! if result.tools_changed
      engine.send(:publish_tools!)
      loader.remove_namespace(engine.plugin_load(name).namespace)
      engine.instance_variable_get(:@plugin_loads)[name] =
        engine.plugin_load(name).with(code_hash: source.code_hash, namespace: namespace, counts: api.counts)
      result.tools_changed
    end

    it "leaves no class of an old load, with the tool's schema changing on some of them" do
      # Coverage with methods: true (script/spec-map record's child.rb) keeps
      # every method it saw, and with it each load's classes, so the count
      # would measure the recording, not chi. Plain runs (CI's
      # parallel_rspec, affected-specs) make the check.
      skip "Coverage (methods: true) is recording: it holds every load's classes" if defined?(Coverage) && Coverage.running?

      src = install("spikey", version(0), dev: true)
      prefix = "#{loader.namespace_for("spikey").name}::PluginLoad"
      built = engine
      gc
      per_load = load_classes(prefix)
      changed = (1..50).count { |n| switch(built, "spikey", src, n) }
      gc

      expect(changed).to be > 10
      # At most one old load besides the current one: Ruby's GC scans a
      # stack loosely, so one may stay by chance on some Rubies; a leak
      # keeps all 50 (51 x per_load).
      expect(load_classes(prefix)).to be <= 2 * per_load
      expect(fire_before_turn(built)).to eq(["v50"])
      expect(built.instance_variable_get(:@command_registry).lookup("/spikey").handler.call("")).to eq("spikey v50")
      expect(built.published_tools["spikey_ping"].handler.call({ name: "spikey_ping", args: { "text" => "x" } }, nil))
        .to eq("pong v50")
      index = built.tools.index
      expect(index.loaded.select { |entry| entry.source == "spikey" }).to eq([built.tools["spikey_ping"]]) if index&.loaded
    end
  end
end
