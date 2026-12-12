# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/memory_bundle/installer"

# Hot reload A1 in a real Engine: the per-bundle load record, and a plugin
# reloaded 50 times through Engine#reload_plugin (the tool index declared,
# the tools published, the record and the old namespace A2's) leaves no
# class of an old load.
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
      record = engine.plugin_runtime.record("spikey")

      expect(record.code_hash).to eq(Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(version(1))}\n"))
      expect(record.namespace.name).to match(/\ASamagotchi::Bundles::B_spikey_\h{4}::PluginLoad\d+\z/)
      expect(record.namespace.const_get(:Plugin)).to be_a(Class)
      expect(record.counts).to include(commands: 1, tools: 1, hooks: 1, services: 0)
      expect(record.guard).to be false
    end

    it "keeps the names it registered, and a reload's record the new version's (plan C3)" do
      src = install("spikey", version(1), dev: true)
      built = engine
      expect(built.plugin_runtime.record("spikey").names)
        .to eq(commands: ["/spikey"], tools: ["spikey_ping"], hooks: ["before_turn"])

      File.write(File.join(src, "plugin.rb"), <<~RUBY)
        class Plugin
          def register(chi)
            chi.command("/spikey", "spikey") { |_args, _ctx| "v2" }
            chi.tool("spikey_pong", "pong", params: { text: { type: "string" } }) { |_args, _ctx| "v2" }
            chi.on(:after_turn) { |_event| nil }
          end
        end
      RUBY
      expect(built.reload_plugin("spikey", ask: ->(_hash) {}).kind).to eq(:reloaded)

      expect(built.plugin_runtime.record("spikey").names)
        .to eq(commands: ["/spikey"], tools: ["spikey_pong"], hooks: ["after_turn"])
      expect(built.plugin_runtime.state.find { |row| row.bundle == "spikey" }.names)
        .to eq(commands: ["/spikey"], tools: ["spikey_pong"], hooks: ["after_turn"])
    end

    it "keeps the running version's names on its record and row when a new version raises in register" do
      src = install("spikey", version(1), dev: true)
      built = engine
      File.write(File.join(src, "plugin.rb"), <<~RUBY)
        class Plugin
          def register(chi)
            chi.tool("spikey_other", "other", params: {}) { |_args, _ctx| "" }
            raise "half done"
          end
        end
      RUBY

      expect(built.reload_plugin("spikey", ask: ->(_hash) {}).kind).not_to eq(:reloaded)
      v1 = { commands: ["/spikey"], tools: ["spikey_ping"], hooks: ["before_turn"] }
      expect(built.plugin_runtime.record("spikey").names).to eq(v1)
      expect(built.plugin_runtime.state.find { |row| row.bundle == "spikey" }.names).to eq(v1)
    end

    it "marks a required plugin a guard" do
      install("guarded", version(1), required: true)
      expect(engine.plugin_runtime.record("guarded").guard).to be true
    end

    it "has no record for a plugin that failed, and keeps the registries for a later build" do
      install("broken", "class Plugin\n  def register(_chi) = raise('boom')\nend\n")
      built = engine
      expect(built.plugin_runtime.record("broken")).to be_nil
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

    it "drops a prompt section's line too, whose label ends with the bundle, and not a longer name's (plan K1b)" do
      routes = engine.instance_variable_get(:@hook_routes)
      allow(routes).to receive(:guardrail_notify)
      routes.plugin_hook_failed("prompt section teach (bundle spikey)", "RuntimeError: x", effect: :section)
      routes.plugin_hook_failed("prompt section teach (bundle spikey2)", "RuntimeError: y", effect: :section)

      expect(routes.forget_bundle_failures("spikey")).to be(true)
      expect(routes.hook_failures_message)
        .to eq("prompt section teach (bundle spikey2) failed (RuntimeError: y): the prompt keeps its last good text, if it has one")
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

    # Whether +value+ is plain data only: no module, class, Proc or other
    # object of a load.
    def plain?(value)
      case value
      when Hash then value.all? { |key, item| key.is_a?(Symbol) && plain?(item) }
      when Array then value.all? { |item| plain?(item) }
      else [String, Integer, TrueClass, FalseClass, NilClass].any? { |kind| value.is_a?(kind) }
      end
    end

    # Version +n+ on disk, reloaded through the Engine's own road
    # (Engine#reload_plugin, /reload's: the build, the switch, the record,
    # the old namespace removed, the tools published), never asked about.
    def switch(engine, name, src, n)
      File.write(File.join(src, "plugin.rb"), version(n, wide: (n % 3).zero?))
      outcome = engine.reload_plugin(name, ask: ->(_hash) {})
      raise "reload #{n}: #{outcome.kind} #{outcome.detail}" unless outcome.kind == :reloaded

      outcome.tools_changed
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
      # Each switch's state rows, held through the count: plain data keeps
      # no load alive.
      rows = []
      changed = (1..50).count { |n| switch(built, "spikey", src, n).tap { rows << built.plugin_runtime.state } }
      gc

      expect(changed).to be > 10
      expect(rows.flatten).to all(satisfy { |row| plain?(row.to_h) })
      expect(rows.last.find { |row| row.bundle == "spikey" }.code_hash).to eq(built.plugin_runtime.record("spikey").code_hash)
      # At most one old load besides the current one: Ruby's GC scans a
      # stack loosely, so one may stay by chance on some Rubies; a leak
      # keeps all 50 (51 x per_load).
      expect(load_classes(prefix)).to be <= 2 * per_load
      expect(loader.namespace_for("spikey").constants.grep(/\APluginLoad/).size).to eq(1)
      expect(built.plugin_runtime.record("spikey").code_hash).to eq(Samagotchi::Plugin::Source.read(
        Samagotchi::InstalledBundles::Dir.new(name: "spikey").plugin_files
      ).code_hash)
      expect(fire_before_turn(built)).to eq(["v50"])
      expect(built.instance_variable_get(:@command_registry).lookup("/spikey").handler.call("")).to eq("spikey v50")
      expect(built.published_tools["spikey_ping"].handler.call({ name: "spikey_ping", args: { "text" => "x" } }, nil))
        .to eq("pong v50")
      index = built.tools.index
      expect(index.loaded.select { |entry| entry.source == "spikey" }).to eq([built.tools["spikey_ping"]]) if index&.loaded
    end

    # Hot reload B1, check 10: every version is kept (bytes once per hash),
    # and keeping them keeps no class of an old load.
    it "keeps the start version, the running one, the --back one and 20 others, and still no class of an old load" do
      skip "Coverage (methods: true) is recording: it holds every load's classes" if defined?(Coverage) && Coverage.running?

      src = install("spikey", version(0), dev: true)
      prefix = "#{loader.namespace_for("spikey").name}::PluginLoad"
      built = engine
      gc
      per_load = load_classes(prefix)
      ((1..25).to_a * 2).each { |n| switch(built, "spikey", src, n) }
      gc

      expect(load_classes(prefix)).to be <= 2 * per_load
      versions = built.plugin_runtime.versions
      list = versions.list("spikey")
      expect(list.size).to eq(26)
      holders = list.select(&:files)
      expect(holders.size).to eq(23) # the start, the running, the --back one and 20 others
      expect(versions.start_version("spikey").files).not_to be_nil
      expect(versions.start_version("spikey").origin.kind).to eq(:start)
      expect(versions.running("spikey").code_hash).to eq(built.plugin_runtime.record("spikey").code_hash)
      expect(versions.running("spikey").origin).to eq(Samagotchi::Plugin::Origin.new(kind: :dev, path: src))
      expect(list.count(&:dropped?)).to eq(3)
      expect(versions.last_good("spikey").code_hash).to eq(list[1].code_hash)
    end

    it "keeps the start version's bytes from its load record" do
      install("spikey", version(0), dev: true)
      built = engine
      record = built.plugin_runtime.record("spikey")
      expect(record.origin).to eq(Samagotchi::Plugin::Origin.new(kind: :start))
      expect(record.source.code_hash).to eq(record.code_hash)
      expect(built.plugin_runtime.versions.start_version("spikey").files.map(&:bytes)).to eq(record.source.files.map(&:raw))
    end
  end
end
