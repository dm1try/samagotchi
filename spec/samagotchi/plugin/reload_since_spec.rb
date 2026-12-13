# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/session_commands"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"

# Plan J2 in a real Engine: a bundle installed after the session started
# comes in with plain /reload NAME, and a plugin from the start that was
# uninstalled since goes out with /reload NAME --out.
RSpec.describe "A bundle installed or uninstalled since the start (/reload NAME, /reload NAME --out)" do
  let(:tmpdir) { Dir.mktmpdir("plugin-reload-since-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
  end

  after { FileUtils.rm_rf(tmpdir) }

  # A plugin of version +word+: a command, a tool, a before_turn hook that
  # marks the event, and +extra+ in #register.
  def version(word, command: "/late", tool: "late_ping", extra: "")
    <<~RUBY
      class Plugin
        def register(chi)
          chi.command(#{command.inspect}, "late") { |_args, _ctx| "late #{word}" }
          chi.tool(#{tool.inspect}, "ping", params: { text: { type: "string" } }) { |_args, _ctx| "pong #{word}" }
          chi.on(:before_turn) { |event| (event[:marks] ||= []) << '#{word}' }
          #{extra}
        end
      end
    RUBY
  end

  # +memories+: memory files the bundle ships ({"a.md" => text}).
  def folder(path, name, source, required: false, memories: {})
    FileUtils.mkdir_p(path)
    File.write(File.join(path, "plugin.rb"), source)
    memories.each { |key, text| File.write(File.join(path, key), text) }
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    plugin["required"] = true if required
    files = memories.transform_values { |text| "sha256:#{Digest::SHA256.hexdigest(text)}" }
    File.write(File.join(path, "manifest.yml"), YAML.dump({ "name" => name, "version" => "1.0.0", "files" => files, "plugin" => plugin }))
    path
  end

  def install(name, source, required: false, memories: {})
    src = folder(File.join(tmpdir, "src-#{name}-#{Digest::SHA256.hexdigest(source)[0, 6]}"), name, source, required: required,
                                                                                                        memories: memories)
    Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true).run
    src
  end

  def uninstall(name) = FileUtils.rm_rf(File.join(Samagotchi::InstalledBundles.dir, name))

  def build_engine = Samagotchi::Engine.new(client: client)

  def reload(engine, line)
    output, status, changed, ask = Samagotchi::ReloadCommand.new(engine: engine).run(line, confirm: true, user_ui: true)
    { output: output, status: status, changed: changed, confirm: ask }
  end

  def fire(engine)
    event = {}
    engine.instance_variable_get(:@hooks).fire(:before_turn, event)
    event[:marks]
  end

  def tools(engine) = engine.instance_variable_get(:@tools)

  def command(engine, name = "/late") = engine.command_registry.lookup(name)&.handler&.call("")

  def short(source) = Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(source)}\n")[0, 8]

  def row(engine, name) = engine.plugin_runtime.state.find { |state_row| state_row.bundle == name }

  def restart = "restart the session"

  # What the registries, the list and the state hold: a refusal leaves it as it was.
  def snapshot(engine)
    hooks = engine.instance_variable_get(:@hooks).instance_variable_get(:@bundle_hooks)
    [engine.command_registry.entries.map { |entry| [entry.name, entry.source] },
     tools(engine).registered.map { |entry| [entry.name, entry.source] },
     hooks.transform_values { |list| list.map { |hook| hook[:bundle] } },
     reload(engine, "")[:output], engine.plugin_runtime.state.map(&:to_h)]
  end

  # The registries and the list (a refused or asked version is kept all
  # the same, so the state's kept count moves).
  def registries(engine) = snapshot(engine).first(4)

  describe "installed after the start" do
    it "comes in with /reload NAME: its command, tool and hook, the answer, and what waits for a restart" do
      engine = build_engine
      install("late", version("L"))
      expect(row(engine, "late").to_h).to include(state: "not_loaded", reload: { can: true })

      answer = reload(engine, "late")
      expect(answer[:status]).to eq(:ok)
      expect(answer[:output].lines.map(&:chomp)).to eq([
        "late@#{short(version("L"))} is in, the installed version (installed after this " \
        "session started): 1 command, 1 tool, 1 hook. From the next turn on.",
        "Its settings wait for a restart (this session keeps what config.yml held at its start).",
        "Its tools changed: the next turn declares them."
      ])
      expect(answer[:changed]).to include(:commands)
      expect([command(engine), tools(engine)["late_ping"]&.source, fire(engine)]).to eq(["late L", "late", ["L"]])
      expect(row(engine, "late").to_h).to include(state: "running", origin: { kind: "installed", path: nil }, reload: { can: true })
      expect(reload(engine, "")[:output]).to include("- late@#{short(version("L"))}")
    end

    it "says its memories can be read now and join the prompt's index later, when no tool change rebuilds the prompt" do
      engine = build_engine
      only_command = "class Plugin\n  def register(chi)\n    chi.command('/late', 'late') { |_a, _c| 'late M' }\n  end\nend\n"
      install("late", only_command, memories: { "late_notes.md" => "notes\n" })

      answer = reload(engine, "late")
      expect(answer[:output].lines.map(&:chomp).drop(1)).to eq([
        "Its settings wait for a restart (this session keeps what config.yml " \
        "held at its start). Its memories can be read now (memory_read); " \
        "the prompt's memory index lists them after a restart, or sooner " \
        "when the prompt is rebuilt."
      ])
      expect(command(engine)).to eq("late M")
    end

    it "says nothing of memories for a bundle whose only .md is its README (the install records memories only)" do
      engine = build_engine
      only_command = "class Plugin\n  def register(chi)\n    chi.command('/late', 'late') { |_a, _c| 'late R' }\n  end\nend\n"
      src = folder(File.join(tmpdir, "src-readme"), "late", only_command)
      File.write(File.join(src, "README.md"), "# late\n")
      Samagotchi::MemoryBundle::Installer.new(source: src, name: "late", scope: "system", strict: true).run
      expect(Samagotchi::InstalledBundles.standing("late").record.files.keys).to eq([])

      answer = reload(engine, "late")
      expect(answer[:output].lines.map(&:chomp).drop(1))
        .to eq(["Its settings wait for a restart (this session keeps what config.yml held at its start)."])
    end

    it "asks before a cache restart for its tool, changing nothing; the apply line loads it with the same words" do
      engine = build_engine
      install("late", version("L"))
      allow(engine).to receive_messages(history?: true, cache_restart_tokens: 41_000)
      before = registries(engine)

      asked = reload(engine, "late")
      expect(asked[:confirm].line).to eq("/reload late --to #{short(version("L"))} --yes")
      expect(registries(engine)).to eq(before)

      done = reload(engine, "late --to #{short(version("L"))} --yes")
      expect(done[:status]).to eq(:ok)
      expect(done[:output]).to start_with("late@#{short(version("L"))} is in, the installed version (installed after this session started)")
      expect(command(engine)).to eq("late L")
    end

    it "still says restart for a guard and for a plugin out of the first scope, changing nothing" do
      engine = build_engine
      install("warden", version("W", command: "/warden", tool: "warden_ping"), required: true)
      install("svc", version("S", command: "/svc", tool: "svc_ping", extra: "chi.init('setup') { sleep }"))
      before = registries(engine)

      expect(reload(engine, "warden")[:output])
        .to start_with("warden was installed after this session started and is a guard (required: true or a fail-closed hook): " \
                       "#{restart}")
      expect(reload(engine, "svc")[:output])
        .to start_with("svc was installed after this session started and can't load on the fly (its version on disk has init tasks): " \
                       "#{restart}")
      expect(registries(engine)).to eq(before)
      expect([command(engine, "/warden"), command(engine, "/svc")]).to eq([nil, nil])
    end

    it "loads no kept version but the installed bytes before its first load: a test bundle's from before the install waits" do
      engine = build_engine
      test = folder(File.join(tmpdir, "test-late"), "late", version("T"))
      reload(engine, "late --from #{test}")
      reload(engine, "late --out")
      install("late", version("L"))
      before = registries(engine)

      [reload(engine, "late --back"), reload(engine, "late --to #{short(version("T"))}")].each do |answer|
        expect(answer[:output]).to start_with("late was installed after this session started: `/reload late` loads it")
      end
      expect(registries(engine)).to eq(before)
      expect(reload(engine, "late")[:output]).to start_with("late@#{short(version("L"))} is in, the installed version")
    end

    it "loads no version kept from an earlier install either: only the installed bytes' hash comes in first" do
      g0, g1, g2 = %w[g0 g1 g2].map { |word| version(word, command: "/gone", tool: "gone_ping") }
      install("gone", g0)
      engine = build_engine
      uninstall("gone")
      install("gone", g1)
      expect(reload(engine, "gone")[:status]).to eq(:ok)
      uninstall("gone")
      expect(reload(engine, "gone --out")[:status]).to eq(:ok)
      install("gone", g2)
      before = registries(engine)

      [reload(engine, "gone --back"), reload(engine, "gone --to #{short(g1)}")].each do |answer|
        expect(answer[:output]).to start_with("gone was installed after this session started: `/reload gone` loads it")
      end
      expect(registries(engine)).to eq(before)
      expect(reload(engine, "gone")[:output]).to start_with("gone@#{short(g2)} is in, the installed version")
      expect(row(engine, "gone").code_hash).to eq(row(engine, "gone").installed[:hash])
    end

    it "is refused for a sender that isn't a person at a UI, in and out alike, changing nothing (the gate stays first)" do
      install("gone", version("g0", command: "/gone", tool: "gone_ping"))
      engine = build_engine
      uninstall("gone")
      install("late", version("L"))
      before = registries(engine)
      ["late", "gone --out"].each do |line|
        output, = Samagotchi::ReloadCommand.new(engine: engine).run(line, confirm: true, user_ui: false)
        expect(output).to eq(Samagotchi::ReloadCommand::REFUSED)
      end
      expect(registries(engine)).to eq(before)
    end

    it "is not tried from a folder: the answer names /reload NAME" do
      engine = build_engine
      install("late", version("L"))
      answer = reload(engine, "late --from #{folder(File.join(tmpdir, "trial"), "late", version("T"))}")
      expect(answer[:output]).to start_with("late was installed after this session started: `/reload late` loads it")
      expect(command(engine)).to be_nil
    end
  end

  describe "uninstalled after the start" do
    it "goes out with --out: its command, tool and hook, no row; --from stays refused and names --out" do
      install("gone", version("g0", command: "/gone", tool: "gone_ping"))
      engine = build_engine
      uninstall("gone")
      expect(row(engine, "gone").reload).to eq(can: false, why: "out_only", detail: nil)
      before = snapshot(engine)

      from = reload(engine, "gone --from #{folder(File.join(tmpdir, "new"), "gone", version("N", command: "/gone", tool: "gone_ping"))}")
      expect(from[:output]).to eq("gone was uninstalled after this session started: `/reload gone --out` takes its plugin out")
      expect(snapshot(engine)).to eq(before)

      out = reload(engine, "gone --out")
      expect(out[:status]).to eq(:ok)
      expect(out[:output]).to start_with("gone is out (was #{short(version("g0", command: "/gone", tool: "gone_ping"))}): " \
                                         "its 1 command, 1 tool, 1 hook are gone. /reload gone --back loads it again")
      expect([command(engine, "/gone"), tools(engine)["gone_ping"], fire(engine)]).to eq([nil, nil, nil])
      expect(row(engine, "gone")).to be_nil
    end

    it "gives core's /share back after the out, and --back brings the start version in again with it" do
      start = version("v0", command: "/share", tool: "sharer_ping")
      install("sharer", start)
      engine = build_engine
      uninstall("sharer")
      expect(command(engine, "/share")).to eq("late v0")

      expect(reload(engine, "sharer --out")[:status]).to eq(:ok)
      expect(engine.command_registry.lookup("/share")&.fallback).to be_a(String)
      back = reload(engine, "sharer --back")
      expect(back[:status]).to eq(:ok)
      expect(command(engine, "/share")).to eq("late v0")
    end

    it "lets a trial of it that went back to its start version out, and the answer after --back says so" do
      start = version("v0", command: "/spikey", tool: "spikey_ping")
      install("spikey", start)
      engine = build_engine
      trial = folder(File.join(tmpdir, "sp"), "spikey", version("A", command: "/spikey", tool: "spikey_ping"))
      reload(engine, "spikey --from #{trial}")
      uninstall("spikey")

      back = reload(engine, "spikey --back")
      expect(back[:status]).to eq(:ok)
      expect(back[:output].lines.map(&:chomp))
        .to include("spikey was uninstalled after this session started: `/reload spikey --out` takes its plugin out")
      expect(command(engine, "/spikey")).to eq("late v0")
      expect(reload(engine, "spikey --from #{trial}")[:output]).to start_with("spikey was uninstalled after this session started")

      expect(reload(engine, "spikey --out")[:status]).to eq(:ok)
      expect(command(engine, "/spikey")).to be_nil
    end
  end
end
