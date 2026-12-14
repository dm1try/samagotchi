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

# Hot reload A2 in a real Engine: /reload NAME (ReloadCommand over
# Engine#reload_plugin, Plugin::Reload) on a --dev bundle edited between
# reloads.
RSpec.describe "Plugin reload (/reload NAME)" do
  let(:tmpdir) { Dir.mktmpdir("plugin-reload-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }
  let(:loader) { Samagotchi::Plugin::Loader }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
  end

  after { FileUtils.rm_rf(tmpdir) }

  # A plugin of version +word+: a command, a tool (+tool+ its name, +wide+
  # a second parameter), a before_turn hook marking the event, and +extra+
  # Ruby inside #register.
  def version(word, command: "/spikey", tool: "spikey_ping", wide: false, extra: "", hook: true, top: "", peer: nil)
    params = wide ? "{ text: { type: 'string' }, loud: { type: 'boolean' } }" : "{ text: { type: 'string' } }"
    <<~RUBY
      #{top}
      class Plugin
        def register(chi)
          #{"chi.command(#{command.inspect}, 'spikey') { |_args, _ctx| 'spikey #{word}' }" if command}
          #{"chi.tool(#{tool.inspect}, 'ping', params: #{params}) { |_args, _ctx| 'pong #{word}' }" if tool}
          #{"chi.peer(#{peer.inspect})" if peer}
          #{"chi.on(:before_turn) { |event| (event[:marks] ||= []) << '#{word}' }" if hook}
          #{extra}
        end
      end
    RUBY
  end

  def manifest(name, source, required: false, parts: {})
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    plugin["required"] = true if required
    plugin["parts"] = parts unless parts.empty?
    YAML.dump("name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin)
  end

  def folder(path, name, source)
    FileUtils.mkdir_p(path)
    File.write(File.join(path, "plugin.rb"), source)
    File.write(File.join(path, "manifest.yml"), manifest(name, source))
    path
  end

  def install(name, source, required: false, dev: true)
    src = File.join(tmpdir, "src-#{name}")
    FileUtils.mkdir_p(src)
    File.write(File.join(src, "plugin.rb"), source)
    File.write(File.join(src, "manifest.yml"), manifest(name, source, required: required))
    Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true, dev: dev).run
    src
  end

  def edit(src, source) = File.write(File.join(src, "plugin.rb"), source)

  def build_engine = Samagotchi::Engine.new(client: client)

  def reload(engine, line, confirm: true, user_ui: true)
    output, status, changed, ask = Samagotchi::ReloadCommand.new(engine: engine).run(line, confirm: confirm, user_ui: user_ui)
    { output: output, status: status, changed: changed, confirm: ask }
  end

  def marks(engine)
    event = {}
    engine.instance_variable_get(:@hooks).fire(:before_turn, event)
    event[:marks]
  end

  def command(engine, line) = engine.command_registry.lookup(line).handler.call(line.split(" ", 2)[1].to_s)

  def ping(engine, name = "spikey_ping")
    engine.published_tools[name].handler.call({ name: name, args: { "text" => "x" } }, nil)
  end

  def code_hash(source) = Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(source)}\n")

  def loads(name) = loader.namespace_for(name).constants.grep(/\APluginLoad/)

  def signalled_version(word, refusal: false, command: "/spikey", tool: "spikey_ping", peer: nil)
    extra = <<~RUBY
      chi.on_reload do |change, _ctx|
        $reload_changes << [change.to, change.form, change.by]
        raise Samagotchi::Plugin::ReloadRefused, "try again later" if #{refusal ? "$reload_refuse" : "false"}
      end
    RUBY
    version(word, command: command, tool: tool, extra: extra, peer: peer)
  end

  describe "a new version on disk" do
    it "swaps a renamed peer, tells the user about both names and leaves no stale declaration" do
      src = install("spikey", version("v1", peer: "probea"))
      engine = build_engine
      expect(engine.peer_registry.declared?("probea")).to be(true)

      edit(src, version("v2", peer: "probeb"))
      answer = reload(engine, "spikey")

      expect(answer[:status]).to eq(:ok)
      expect(answer[:output]).to include("1 peer", "Peer probea is no longer declared", "Peer probeb is declared now")
      expect(engine.peer_registry.declared?("probea")).to be(false)
      expect(engine.peer_registry.declared?("probeb")).to be(true)
    end

    it "reloads the shipped claude-peer bundle and keeps claude declared" do
      shipped = File.expand_path("../../../lib/samagotchi/bundles/claude-peer", __dir__)
      source = File.join(tmpdir, "claude-peer")
      FileUtils.cp_r(shipped, source)
      Samagotchi::MemoryBundle::Installer.new(source: source, name: "claude-peer", scope: "system",
                                              strict: true, dev: true, shipped_dir: File.dirname(source)).run
      engine = build_engine
      expect(engine.peer_registry.declared?("claude")).to be(true)

      File.open(File.join(source, "plugin.rb"), "a") { |file| file.puts "# reload edit" }
      answer = reload(engine, "claude-peer")

      expect(answer[:status]).to eq(:ok)
      expect(answer[:output]).to include("claude-peer reloaded")
      expect(engine.peer_registry.declared?("claude")).to be(true)
    end

    it "refuses a peer name another bundle owns and leaves the running declaration unchanged" do
      owner = install("owner", version("owner", command: "/owner", tool: "owner_ping", peer: "shared"))
      src = install("spikey", version("v1", peer: "probea"))
      engine = build_engine
      expect(File).to exist(owner)
      edit(src, version("v2", peer: "shared"))

      answer = reload(engine, "spikey")

      expect(answer[:status]).to eq(:error)
      expect(answer[:output]).to include("peer shared is already declared (owner)", "still running")
      expect(engine.peer_registry.declared?("probea")).to be(true)
      expect(engine.peer_registry.declared?("shared")).to be(true)
    end

    it "reports pairing and untaken mail when a peer name is dropped" do
      src = install("spikey", version("v1", peer: "probe"))
      engine = build_engine
      session_id = "peer-reload-session"
      state_dir = File.join(tmpdir, "sessions")
      FileUtils.mkdir_p(state_dir)
      engine.instance_variable_set(:@session, Struct.new(:id, :toolkit).new(session_id, nil))
      engine.session_state_dir = state_dir
      notes = []
      allow(engine).to receive(:plugin_note) { |text| notes << text }
      Samagotchi::PeerMailbox.pair(session_id, "probe", address: "socket", from: "spec", state_dir: state_dir)
      2.times do |n|
        Samagotchi::PeerMailbox.post(session_id, "probe", text: "waiting #{n}", summary: nil, wake: false, re: nil,
                                     state_dir: state_dir)
      end
      edit(src, version("v2"))

      answer = reload(engine, "spikey")

      expect(answer[:output]).to include("Peer probe is no longer declared", "this session's pairing with Probe stays", "2 messages wait")
      expect(notes.last).to include("Peer probe is no longer declared", "2 messages wait")
    end

    it "reloads when peer facts cannot read the receipts file" do
      src = install("spikey", version("v1", peer: "probe"))
      engine = build_engine
      engine.instance_variable_set(:@session, Struct.new(:id, :toolkit).new("peer-reload-session", nil))
      engine.session_state_dir = File.join(tmpdir, "sessions")
      allow(Samagotchi::PeerReceipts).to receive(:read).and_raise(IOError, "receipts unreadable")
      allow(Samagotchi::Log).to receive(:warn).and_call_original
      edit(src, version("v2"))

      answer = reload(engine, "spikey")

      expect(answer[:status]).to eq(:ok)
      expect(answer[:output]).to include("Peer probe is no longer declared")
      expect(answer[:output]).not_to include("pairing", "message wait")
      expect(Samagotchi::Log).to have_received(:warn).with(
        :plugins, "plugin_reload_peer_facts_failed",
        sid: "peer-reload-session", peer: "probe", error: "IOError", msg: "receipts unreadable"
      )
    end

    it "runs the new version's hook, command and tool, and none of the old one's" do
      src = install("spikey", version("v1"))
      engine = build_engine
      expect([marks(engine), command(engine, "/spikey"), ping(engine)]).to eq([["v1"], "spikey v1", "pong v1"])
      old_namespace = engine.plugin_runtime.record("spikey").namespace

      edit(src, version("v2"))
      answer = reload(engine, " spikey")

      expect(answer[:status]).to eq(:ok)
      expect(answer[:output]).to start_with("spikey reloaded: #{code_hash(version("v1"))[0, 8]} → #{code_hash(version("v2"))[0, 8]}, " \
                                            "1 command, 1 tool, 1 hook. From the next turn on.")
      expect([marks(engine), command(engine, "/spikey"), ping(engine)]).to eq([["v2"], "spikey v2", "pong v2"])
      expect(engine.plugin_runtime.record("spikey").code_hash).to eq(code_hash(version("v2")))
      expect(loads("spikey")).to eq([engine.plugin_runtime.record("spikey").namespace.name.split("::").last.to_sym])
      expect(old_namespace.name).not_to be_nil # the module object lives on, unnamed in its parent
      expect(loader.namespace_for("spikey").const_defined?(old_namespace.name.split("::").last, false)).to be false
    end

    it "answers that it already runs the bytes on disk, running no new code" do
      install("spikey", version("v1", top: "$reload_top = ($reload_top || 0) + 1"))
      engine = build_engine
      before = $reload_top

      answer = reload(engine, "spikey")

      expect(answer).to include(status: :ok, output: "spikey: already running what is on disk (#{code_hash(version("v1", top: "$reload_top = ($reload_top || 0) + 1"))[0, 8]})")
      expect($reload_top).to eq(before)
    end

    it "keeps the declared tools byte-identical and the prompts unbuilt when the schemas are unchanged" do
      src = install("spikey", version("v1"))
      engine = build_engine
      before = engine.published_tools.registered.map { |entry| [entry.name, entry.schema] }
      allow(engine).to receive(:prompt_changed!).and_call_original

      edit(src, version("v2"))
      expect(reload(engine, "spikey")[:output]).not_to include("tools changed")

      expect(engine.published_tools.registered.map { |entry| [entry.name, entry.schema] }).to eq(before)
      expect(engine).not_to have_received(:prompt_changed!)
    end

    it "lets the reloaded version's chi.tools_changed! reach the Engine, and not a refused build's" do
      keep = "$reload_chi = chi"
      src = install("spikey", version("v1"))
      engine = build_engine
      allow(engine).to receive(:prompt_changed!).and_call_original

      edit(src, version("v2", extra: "#{keep}; chi.tools_changed!"))
      reload(engine, "spikey")
      expect(engine).not_to have_received(:prompt_changed!)

      $reload_chi.tools_changed!
      expect(engine).to have_received(:prompt_changed!).once
    end
  end

  describe "a broken edit" do
    it "names the file and line, keeps the old version running and leaves no namespace of the failed build" do
      src = install("spikey", version("v1"))
      engine = build_engine
      edit(src, "class Plugin\n  def register(chi)\n    chi.command('/spikey', 'x') { 'y' }\n    raise 'boom from v2'\n  end\nend\n")

      answer = reload(engine, "spikey")

      expect(answer[:status]).to eq(:error)
      expect(answer[:output]).to eq("spikey not reloaded: RuntimeError: boom from v2 (#{File.realpath(File.join(src, "plugin.rb"))}:4); " \
                                    "still running #{code_hash(version("v1"))[0, 8]}")
      expect([marks(engine), command(engine, "/spikey"), ping(engine)]).to eq([["v1"], "spikey v1", "pong v1"])
      expect(loads("spikey").size).to eq(1)
      # Kept before it ran (hot reload B1), then listed as refused without its bytes.
      refused = engine.plugin_runtime.versions.list("spikey").reject(&:loaded?).first
      expect([refused.refused, refused.files, refused.loaded?]).to eq(["RuntimeError: boom from v2", nil, false])
      expect(engine.plugin_runtime.versions.running("spikey").code_hash).to eq(code_hash(version("v1")))
    end

    it "says a syntax error's line" do
      src = install("spikey", version("v1"))
      engine = build_engine
      edit(src, "class Plugin\n  def register(chi\nend\n")

      expect(reload(engine, "spikey")[:output]).to match(/\Aspikey not reloaded: SyntaxError: .*plugin\.rb:\d+.*\); still running \h{8}\z/)
      expect(loads("spikey").size).to eq(1)
    end

    it "changes nothing when the switch raises half way" do
      src = install("spikey", version("v1"))
      engine = build_engine
      commands = engine.command_registry.listing
      edit(src, version("v2", command: "/spikey-two"))
      allow(engine.instance_variable_get(:@hooks)).to receive(:swap_bundle).and_raise("hooks broke")

      expect(reload(engine, "spikey")[:output]).to start_with("spikey not reloaded: RuntimeError: hooks broke; still running")
      expect(engine.command_registry.listing).to eq(commands)
      expect([marks(engine), command(engine, "/spikey"), ping(engine)]).to eq([["v1"], "spikey v1", "pong v1"])
      expect(loads("spikey").size).to eq(1)
    end

    it "keeps a switch whose publishing raised: its record, one namespace, the lines gone, and says what failed" do
      src = install("spikey", version("v1"))
      engine = build_engine
      edit(src, version("v2"))
      allow(engine).to receive(:publish_tools!).and_raise("publish broke")

      answer = reload(engine, "spikey")

      expect(answer[:status]).to eq(:ok)
      expect(answer[:output]).to start_with("spikey reloaded: #{code_hash(version("v1"))[0, 8]} → #{code_hash(version("v2"))[0, 8]}")
      expect(answer[:output]).to include("But publishing its tools failed (RuntimeError: publish broke)")
      expect(engine.plugin_runtime.record("spikey").code_hash).to eq(code_hash(version("v2")))
      expect([marks(engine), command(engine, "/spikey"), loads("spikey").size]).to eq([["v2"], "spikey v2", 1])

      allow(engine).to receive(:publish_tools!).and_call_original
      edit(src, version("v3"))
      expect(reload(engine, "spikey")[:output]).to start_with("spikey reloaded: #{code_hash(version("v2"))[0, 8]} →")
      expect([command(engine, "/spikey"), ping(engine), loads("spikey").size]).to eq(["spikey v3", "pong v3", 1])
    end

    it "still rebuilds the prompt after a switch that changed a tool when publishing raised, and never for a failed switch" do
      src = install("spikey", version("v1"))
      engine = build_engine
      allow(engine).to receive(:prompt_changed!).and_call_original
      edit(src, version("v2", tool: "spikey_pong", command: "/spikey-two"))
      allow(engine.instance_variable_get(:@hooks)).to receive(:swap_bundle).and_raise("hooks broke")
      expect(reload(engine, "spikey")[:output]).to start_with("spikey not reloaded: RuntimeError: hooks broke")
      expect(engine).not_to have_received(:prompt_changed!)

      allow(engine.instance_variable_get(:@hooks)).to receive(:swap_bundle).and_call_original
      allow(engine).to receive(:publish_tools!).and_raise("publish broke")
      answer = reload(engine, "spikey")
      expect(answer[:output]).to include("But publishing its tools failed (RuntimeError: publish broke)")
      expect(engine).to have_received(:prompt_changed!).once
    end

    it "removes the build's namespace when the question or the tools' comparison raises" do
      src = install("spikey", version("v1"))
      engine = build_engine
      edit(src, version("v2", tool: "spikey_pong"))

      expect { engine.reload_plugin("spikey", ask: ->(_hash) { raise "ask broke" }) }.to raise_error("ask broke")
      expect([loads("spikey").size, ping(engine)]).to eq([1, "pong v1"])

      allow(Samagotchi::Plugin::ToolSpec).to receive(:differs?).and_raise("compare broke")
      expect { engine.reload_plugin("spikey", ask: ->(_hash) {}) }.to raise_error("compare broke")
      expect([loads("spikey").size, ping(engine), command(engine, "/spikey")]).to eq([1, "pong v1", "spikey v1"])
    end
  end

  describe "what is refused before any new code runs" do
    it "refuses a sender who is not a person at a UI" do
      src = install("spikey", version("v1"))
      engine = build_engine
      edit(src, version("v2"))

      expect(reload(engine, "spikey", user_ui: false)).to include(status: :error, output: Samagotchi::ReloadCommand::REFUSED)
      expect(command(engine, "/spikey")).to eq("spikey v1")
    end

    it "is the catalog's /reload, queued for a running turn's end" do
      expect(Samagotchi::SessionCommandCatalog::RELOAD_COMMAND).to eq(Samagotchi::ReloadCommand::NAME)
      expect(Samagotchi::SessionCommandCatalog.builtin_registry.mid_turn("/reload spikey")).to eq(:queue)
    end

    it "says so for no such bundle, no plugin, or bad words" do
      engine = build_engine
      expect(reload(engine, "nope")[:output]).to eq("no bundle named nope is installed")
      expect(reload(engine, "a b")[:output]).to eq(Samagotchi::ReloadCommand::USAGE)
      expect(reload(engine, "../x")[:output]).to eq(Samagotchi::ReloadCommand::USAGE)
    end

    it "reloads a plugin service cold, starting the new service before stopping the old one" do
      log = []
      $svc_log = log
      src = install("svc", version("v1", extra: "chi.service('s', eager: true) { |svc| svc.on_stop { $svc_log << :stop_v1 }; $svc_log << :start_v1; :v1 }"))
      engine = build_engine
      edit(src, version("v2", extra: "chi.service('s', eager: true) { |svc| svc.on_stop { $svc_log << :stop_v2 }; $svc_log << :start_v2; :v2 }"))

      answer = reload(engine, "svc")

      expect(answer[:status]).to eq(:ok)
      expect(log).to eq(%i[start_v1 start_v2 stop_v1])
      expect(engine.instance_variable_get(:@services).to_a.map(&:state)).to eq([:running])
      engine.shutdown
      expect(log).to eq(%i[start_v1 start_v2 stop_v1 stop_v2])
    end

    it "does not start a new eager service when the cache question is declined" do
      src = install("spikey", version("v1"))
      engine = build_engine
      started = []
      $svc_started = started
      edit(src, version("v2", tool: "new_ping", extra: "chi.service('s', eager: true) { $svc_started << :started }"))
      allow(engine).to receive_messages(history?: true, cache_restart_tokens: 41_000, cache_restart_cached: nil, cache_restart_price: nil)

      answer = reload(engine, "spikey")

      expect(answer[:status]).to eq(:ok)
      expect(answer[:confirm]).not_to be_nil
      expect(started).to be_empty
      expect(command(engine, "/spikey")).to eq("spikey v1")
      expect(loads("spikey").size).to eq(1)
    end

    it "puts a service the reloaded version starts after its register in the Engine's list, stopped at shutdown" do
      src = install("spikey", version("v1"))
      engine = build_engine
      edit(src, version("v2", command: nil, extra: <<~RUBY))
        chi.command("/spikey", "late") do |_args, _ctx|
          chi.service(:late, eager: true) { |svc| svc.on_stop { $late_stopped = true }; :up }
          "started"
        end
      RUBY
      $late_stopped = false

      expect(reload(engine, "spikey")[:status]).to eq(:ok)
      expect(command(engine, "/spikey")).to eq("started")
      engine.shutdown
      expect($late_stopped).to be(true)
    end

    it "answers restart for a guard: required: true, or a new fail-closed hook" do
      install("guarded", version("g", command: "/guarded", tool: "guarded_tool"), required: true)
      src = install("spikey", version("v1"))
      engine = build_engine
      expect(reload(engine, "guarded")[:output]).to start_with("guarded is a guard (required: true or a fail-closed hook): restart the session")

      edit(src, version("v2", extra: "chi.on(:before_tool_call, on_error: :fail_closed) { |_e| }"))
      expect(reload(engine, "spikey")[:output]).to start_with("spikey is a guard")
      expect(command(engine, "/spikey")).to eq("spikey v1")
    end

    it "says restart for a required plugin that failed at the start, naming why" do
      src = install("guarded", "class Plugin\n  def register(_chi) = raise('broken guard')\nend\n", required: true)
      engine = build_engine
      edit(src, version("g", command: "/guarded", tool: "guarded_tool"))

      expect(reload(engine, "guarded")[:output])
        .to start_with("guarded is a required plugin that failed to load at this session's start: restart the session to load it")
      expect(engine.command_registry.lookup("/guarded")).to be_nil
    end

    it "gives a normal install's edited file today's refusal" do
      install("spikey", version("v1"), dev: false)
      engine = build_engine
      installed = Samagotchi::InstalledBundles::Dir.new(name: "spikey").plugin_files.last.last
      File.write(installed, version("v2"))

      expect(reload(engine, "spikey")[:output]).to match(%r{\Aspikey not reloaded: bundle spikey's plugin/plugin\.rb differs from the installed one \(reinstall the bundle\); still running \h{8}\z})
      expect(command(engine, "/spikey")).to eq("spikey v1")
    end

    it "says a dev folder's new part isn't linked, and keeps the old version" do
      src = install("spikey", version("v1"))
      engine = build_engine
      File.write(File.join(src, "helpers.rb"), "HELPER = 1\n")
      edit(src, version("v2"))
      File.write(File.join(src, "manifest.yml"), manifest("spikey", version("v2"), parts: { "helpers.rb" => "sha256:x" }))

      expect(reload(engine, "spikey")[:output]).to match(
        %r{\Aspikey not reloaded: its folder's manifest.yml names helpers.rb, which the dev install didn't link: run chi bundle install --dev PATH again, then /reload spikey; still running \h{8}\z}
      )
      expect(command(engine, "/spikey")).to eq("spikey v1")
    end

    it "loads a bundle installed after the session started with /reload NAME (plan J2), and tries no folder of it" do
      engine = build_engine
      install("later", version("v1"))
      trial = File.join(tmpdir, "later-trial")
      FileUtils.mkdir_p(trial)
      expect(reload(engine, "later --from #{trial}")[:output])
        .to eq("later was installed after this session started: `/reload later` loads it, or restart the session")
      expect(reload(engine, "later")[:output]).to start_with("later@#{code_hash(version("v1"))[0, 8]} is in, the installed version")
    end
  end

  describe "the reload lifecycle signal" do
    it "asks before building, with the full target hash and the correct form and author" do
      $reload_changes = []
      src = install("spikey", signalled_version("v0"))
      engine = build_engine
      source = signalled_version("v1")
      File.write(File.join(src, "plugin.rb"), source)

      expect(reload(engine, "spikey")[:status]).to eq(:ok)
      v2 = signalled_version("v2")
      trial = File.join(tmpdir, "trial")
      folder(trial, "spikey", v2)
      expect(reload(engine, "spikey --from #{trial}")[:status]).to eq(:ok)
      v2_hash = code_hash(v2)
      expect(reload(engine, "spikey --back")[:status]).to eq(:ok)
      expect(reload(engine, "spikey --to #{v2_hash}")[:status]).to eq(:ok)

      test_source = signalled_version("test", command: "/testprobe", tool: "testprobe_ping", peer: "testpeer")
      test_folder = File.join(tmpdir, "test-plugin")
      folder(test_folder, "probe", test_source)
      expect(reload(engine, "probe --from #{test_folder}")[:status]).to eq(:ok)
      taken_out = reload(engine, "probe --out")
      expect(taken_out[:status]).to eq(:ok)
      expect(taken_out[:output]).to include("Peer testpeer is no longer declared")

      expect($reload_changes).to eq([
        [code_hash(source), :installed, :user],
        [v2_hash, :from, :user],
        [code_hash(source), :back, :user],
        [v2_hash, :to, :user],
        [nil, :out, :user]
      ])
    end

    it "leaves the record, registries and kept versions unchanged when the running check refuses" do
      $reload_changes = []
      $reload_refuse = false
      src = install("spikey", signalled_version("v0", refusal: true))
      engine = build_engine
      File.write(File.join(src, "plugin.rb"), signalled_version("v1", refusal: true))
      expect(reload(engine, "spikey")[:status]).to eq(:ok)
      trial = File.join(tmpdir, "trial-refusal")
      folder(trial, "spikey", signalled_version("v2", refusal: true))
      expect(reload(engine, "spikey --from #{trial}")[:status]).to eq(:ok)
      folder(trial, "spikey", signalled_version("v3", refusal: true))

      running = engine.plugin_runtime.record("spikey")
      kept = engine.plugin_runtime.versions.list("spikey").map { |item| [item.code_hash, item.ran, item.refused] }
      before = [command(engine, "/spikey"), ping(engine), marks(engine), engine.command_registry.entries.map(&:name)]
      $reload_refuse = true
      expect(loader).not_to receive(:build)

      [
        "spikey", "spikey --from #{trial}", "spikey --back",
        "spikey --to #{code_hash(signalled_version("v1", refusal: true))}"
      ].each do |line|
        answer = reload(engine, line)
        expect(answer[:status]).to eq(:error)
        expect(answer[:output]).to eq("spikey refused the reload: try again later. Nothing changed.")
      end

      expect(engine.plugin_runtime.record("spikey")).to equal(running)
      expect(engine.plugin_runtime.versions.list("spikey").map { |item| [item.code_hash, item.ran, item.refused] }).to eq(kept)
      expect([command(engine, "/spikey"), ping(engine), marks(engine), engine.command_registry.entries.map(&:name)]).to eq(before)
    ensure
      $reload_refuse = false
    end

    it "passes ReloadFacts to a replacement, but nil at session start and on a first test load" do
      $reload_facts = []
      capture = "$reload_facts << chi.ctx.reload&.to_h"
      installed = version("v0", extra: capture)
      src = install("spikey", installed)
      engine = build_engine
      replacement = version("v1", extra: capture)
      File.write(File.join(src, "plugin.rb"), replacement)

      expect($reload_facts).to eq([nil])
      expect(reload(engine, "spikey")[:status]).to eq(:ok)
      expect($reload_facts.last).to eq(from: code_hash(installed), form: :installed, by: :user)

      first_test = version("test", command: "/testprobe", tool: "testprobe_ping", extra: capture)
      folder(File.join(tmpdir, "first-test"), "probe", first_test)
      expect(reload(engine, "probe --from #{File.join(tmpdir, "first-test")}")[:status]).to eq(:ok)
      expect($reload_facts.last).to be_nil
    end

    it "reports a ReloadRefused from register in the new plugin's words" do
      old = version("old")
      src = install("spikey", old)
      engine = build_engine
      refused = version("new", extra: 'raise Samagotchi::Plugin::ReloadRefused, "the state format changed"')
      File.write(File.join(src, "plugin.rb"), refused)

      output = reload(engine, "spikey")[:output]
      expect(output).to start_with(
        "spikey not reloaded: spikey's version #{code_hash(refused)[0, 8]} refused to replace #{code_hash(old)[0, 8]}: " \
        "the state format changed"
      )
      expect(output).to end_with("; still running #{code_hash(old)[0, 8]}")
      expect(command(engine, "/spikey")).to eq("spikey old")
    end

    it "checks a new guard before its no_reload signal" do
      src = install("spikey", version("old"))
      engine = build_engine
      replacement = version("new", extra: <<~RUBY)
        chi.no_reload("do not replace")
        chi.on(:before_tool_call, on_error: :fail_closed) { |_event| }
      RUBY
      File.write(File.join(src, "plugin.rb"), replacement)

      expect(reload(engine, "spikey")[:output]).to start_with("spikey is a guard")
    end
  end

  describe "the failure lines" do
    it "shows a broken hook's line again for a broken version loaded after a first one" do
      raising = ->(word) { version(word, extra: "chi.on(:after_turn) { |_e| raise 'boom #{word}' }") }
      src = install("spikey", raising.call("v1"))
      engine = build_engine
      routes = engine.instance_variable_get(:@hook_routes)
      allow(routes).to receive(:guardrail_notify)
      2.times { engine.instance_variable_get(:@hooks).fire(:after_turn, {}) }
      expect(routes).to have_received(:guardrail_notify).once

      edit(src, raising.call("v2"))
      expect(reload(engine, "spikey")[:changed]).to eq([:plugin_warnings])
      engine.instance_variable_get(:@hooks).fire(:after_turn, {})
      expect(routes).to have_received(:guardrail_notify).with(/boom v2/, label: "plugins")
    end

    it "loads a plugin that failed at the start once it is fixed, and its failure line goes" do
      install("other", "class Plugin\n  def register(_chi) = raise('other boom')\nend\n")
      src = install("spikey", "class Plugin\n  def register(_chi) = raise('boom')\nend\n")
      engine = build_engine
      engine.announce_load_events!
      expect(engine.plugin_warning).to include("bundle spikey").and include("bundle other")

      edit(src, version("v2"))
      answer = reload(engine, "spikey")

      expect(answer[:output]).to start_with("spikey loaded (#{code_hash(version("v2"))[0, 8]}); its failure line goes, 1 command")
      expect(answer[:changed]).to contain_exactly(:commands, :plugin_warnings)
      expect(engine.plugin_warning).not_to include("bundle spikey")
      expect(engine.plugin_warning).to include("bundle other")
      expect(command(engine, "/spikey")).to eq("spikey v2")
    end
  end

  # Hot reload B1: a load that no longer runs (switched away while a hook
  # of it was still running, or a thread of its own) shows no line and
  # stages no tools; its failure marks its own version.
  describe "a load that no longer runs" do
    let(:entered) { Queue.new }
    let(:gate) { Queue.new }

    before do
      stub_const("B1Entered", entered)
      stub_const("B1Gate", gate)
      allow(Samagotchi::Log).to receive(:warn).and_call_original
    end

    def blocking(word) = version(word, extra: "chi.on(:after_turn) { |_e| ::B1Entered << 1; ::B1Gate.pop; raise 'late boom #{word}' }")

    def raising(word) = version(word, extra: "chi.on(:after_turn) { |_e| raise 'boom #{word}' }")

    it "marks its own version on a late hook failure, shows no line, and the running version's first failure still shows" do
      src = install("spikey", blocking("v1"))
      engine = build_engine
      routes = engine.instance_variable_get(:@hook_routes)
      allow(routes).to receive(:guardrail_notify)
      hooks = engine.instance_variable_get(:@hooks)
      late = Thread.new { hooks.fire(:after_turn, {}) } # thread-ok: a spec's own thread, joined below
      entered.pop
      edit(src, raising("v2"))
      expect(reload(engine, "spikey")[:status]).to eq(:ok)
      gate << 1
      join!(late, "the late hook")

      expect(routes).not_to have_received(:guardrail_notify)
      expect(routes.hook_failures_message).to be_nil
      old = engine.plugin_runtime.versions.matching("spikey", code_hash(blocking("v1"))).first
      expect(old.failure.error).to eq("RuntimeError: late boom v1")
      expect(old.failure.hook).to eq("plugin.rb (bundle spikey) after_turn hook")
      expect(engine.plugin_runtime.versions.running("spikey").failure).to be_nil
      expect(Samagotchi::Log).to have_received(:warn).with(
        :plugins, "plugin_hook_failed_retired", hash_including(bundle: "spikey", code_hash: code_hash(blocking("v1")))
      )

      hooks.fire(:after_turn, {})
      expect(routes).to have_received(:guardrail_notify).with(/after_turn hook failed \(RuntimeError: boom v2\)/, label: "plugins").once
      expect(engine.plugin_runtime.versions.running("spikey").failure.error).to eq("RuntimeError: boom v2")
    end

    it "counts the new load as running between its switch and its record: a hook failure there shows its line" do
      src = install("spikey", version("v1"))
      engine = build_engine
      routes = engine.instance_variable_get(:@hook_routes)
      allow(routes).to receive(:guardrail_notify)
      hooks = engine.instance_variable_get(:@hooks)
      allow(Samagotchi::Plugin::Swap).to receive(:call).and_wrap_original do |original, *args, **kwargs|
        result = original.call(*args, **kwargs)
        # Inside the window: swapped, the old record still current.
        expect(engine.plugin_runtime.record("spikey").code_hash).to eq(code_hash(version("v1")))
        join!(Thread.new { hooks.fire(:after_turn, {}) }, "the hook in the window") # thread-ok: joined here
        result
      end
      edit(src, raising("v2"))
      expect(reload(engine, "spikey")[:status]).to eq(:ok)

      expect(routes).to have_received(:guardrail_notify).with(/after_turn hook failed \(RuntimeError: boom v2\)/, label: "plugins")
      expect(engine.plugin_runtime.pending_load("spikey")).to be_nil
    end

    it "finishes the switch when keeping the version raises: the record, one namespace, the lines gone" do
      src = install("spikey", raising("v1"))
      engine = build_engine
      routes = engine.instance_variable_get(:@hook_routes)
      allow(routes).to receive(:guardrail_notify)
      engine.instance_variable_get(:@hooks).fire(:after_turn, {})
      allow(engine.plugin_runtime.versions).to receive(:ran).and_raise(RuntimeError, "keep broke")
      edit(src, version("v2"))

      expect(reload(engine, "spikey")[:status]).to eq(:ok)
      expect(engine.plugin_runtime.record("spikey").code_hash).to eq(code_hash(version("v2")))
      expect(loads("spikey").size).to eq(1)
      expect(routes.hook_failures_message).to be_nil
      expect(Samagotchi::Log).to have_received(:warn).with(:plugins, "plugin_version_keep_failed", hash_including(bundle: "spikey"))
    end

    it "clears the pending load when the switch is undone" do
      src = install("spikey", version("v1"))
      engine = build_engine
      allow(Samagotchi::Plugin::Swap).to receive(:call).and_raise(RuntimeError, "half way")
      edit(src, version("v2"))
      expect(reload(engine, "spikey")[:status]).to eq(:error)
      expect(engine.plugin_runtime.pending_load("spikey")).to be_nil
    end

    it "marks the running version on its own hook failure, with today's line" do
      install("spikey", raising("v1"))
      engine = build_engine
      routes = engine.instance_variable_get(:@hook_routes)
      allow(routes).to receive(:guardrail_notify)
      engine.instance_variable_get(:@hooks).fire(:after_turn, {})
      expect(routes).to have_received(:guardrail_notify).with(/boom v1/, label: "plugins")
      expect(engine.plugin_runtime.versions.running("spikey").failure.error).to eq("RuntimeError: boom v1")
    end

    it "marks a reloaded version on its hook failure: the registries' copy kept running and versions" do
      src = install("spikey", version("v1"))
      engine = build_engine
      routes = engine.instance_variable_get(:@hook_routes)
      allow(routes).to receive(:guardrail_notify)
      edit(src, raising("v2"))
      expect(reload(engine, "spikey")[:status]).to eq(:ok)

      engine.instance_variable_get(:@hooks).fire(:after_turn, {})
      expect(engine.plugin_runtime.versions.running("spikey")).to have_attributes(
        code_hash: code_hash(raising("v2")), failure: have_attributes(error: "RuntimeError: boom v2")
      )
      expect(routes).to have_received(:guardrail_notify).with(/after_turn hook failed \(RuntimeError: boom v2\)/, label: "plugins").once
    end

    it "drops a chi.replace_tools from a switched-away version, with a log record" do
      keeper = version("v1", extra: "::B1Gate << chi")
      src = install("spikey", keeper)
      engine = build_engine
      old_chi = gate.pop
      edit(src, version("v2"))
      reload(engine, "spikey")

      old_chi.replace_tools { |set| set.tool("spikey_stale", "stale") { |_args, _ctx| "stale" } }
      engine.apply_staged_tools!

      expect(engine.published_tools["spikey_stale"]).to be_nil
      expect(ping(engine)).to eq("pong v2")
      expect(Samagotchi::Log).to have_received(:warn).with(
        :plugins, "plugin_replace_tools_retired", hash_including(bundle: "spikey", code_hash: code_hash(keeper))
      )
    end

    it "still stages the running version's chi.replace_tools" do
      install("spikey", version("v1", extra: "::B1Gate << chi"))
      engine = build_engine
      gate.pop.replace_tools { |set| set.tool("spikey_fresh", "fresh") { |_args, _ctx| "fresh" } }
      engine.apply_staged_tools!
      expect(engine.published_tools["spikey_fresh"]).not_to be_nil
    end
  end

  describe "the question before a cache restart" do
    before { allow_any_instance_of(Samagotchi::Engine).to receive_messages(history?: true, cache_restart_tokens: 41_000, cache_restart_cached: nil, cache_restart_price: nil) }

    it "asks first when a declared tool changes, naming the hash; --to HASH --yes applies" do
      src = install("spikey", version("v1"))
      engine = build_engine
      edit(src, version("v2", tool: "spikey_pong"))
      short = code_hash(version("v2", tool: "spikey_pong"))[0, 8]

      asked = reload(engine, "spikey")
      expect(asked[:status]).to eq(:ok)
      expect(asked[:output]).to start_with("spikey's version on disk (#{short}) declares spikey_pong; drops spikey_ping.\n" \
                                           "The next turn starts without a prompt cache")
      expect(asked[:confirm].line).to eq("/reload spikey --to #{short} --yes")
      expect(asked[:confirm].button).to eq("Reload")
      expect(engine.published_tools["spikey_ping"]).not_to be_nil
      expect(loads("spikey").size).to eq(1)
      asked_version = engine.plugin_runtime.versions.matching("spikey", short).first
      expect([asked_version.asked, asked_version.loaded?, asked_version.files.nil?]).to eq([true, false, false])

      applied = reload(engine, "spikey --to #{short} --yes")
      expect(applied[:output]).to end_with("Its tools changed: the next turn declares them; the prompt cache restarts once.")
      expect(engine.published_tools["spikey_pong"]).not_to be_nil
      expect(engine.published_tools["spikey_ping"]).to be_nil
    end

    it "applies the bytes the question named, not an edit made after it, reading no disk" do
      src = install("spikey", version("v1"))
      engine = build_engine
      edit(src, version("v2", wide: true))
      first = reload(engine, "spikey")[:confirm].line

      edit(src, version("v3", wide: true))
      allow(Samagotchi::Plugin::Source).to receive(:read).and_call_original
      applied = reload(engine, first.delete_prefix("/reload "))

      expect(applied[:output]).to start_with("spikey@#{code_hash(version("v2", wide: true))[0, 8]} (the installed one " \
                                             "(linked from #{src}))")
      expect(Samagotchi::Plugin::Source).not_to have_received(:read)
      expect(ping(engine)).to eq("pong v2")
    end

    it "takes a lone word after --yes as the bundle's name, never as a hash" do
      src = install("cafebabe", version("v1", command: "/cafe", tool: "cafe_tool"))
      engine = build_engine
      edit(src, version("v2", command: "/cafe", tool: "cafe_tool"))

      expect(reload(engine, "--yes cafebabe")[:output]).to start_with("cafebabe reloaded:")
      expect(command(engine, "/cafe")).to eq("spikey v2")
    end

    it "reads --yes, with or without a hash, as plain /reload NAME: it never skips the question" do
      src = install("spikey", version("v1"))
      engine = build_engine
      edit(src, version("v2", wide: true))
      short = code_hash(version("v2", wide: true))[0, 8]

      ["spikey --yes", "spikey --yes #{short}", "spikey -y #{short}"].each do |line|
        expect(reload(engine, line)[:confirm].line).to eq("/reload spikey --to #{short} --yes")
      end
      expect(ping(engine)).to eq("pong v1")
    end

    it "never asks when the tools are unchanged" do
      src = install("spikey", version("v1"))
      engine = build_engine
      edit(src, version("v2"))
      expect(reload(engine, "spikey")[:confirm]).to be_nil
      expect(command(engine, "/spikey")).to eq("spikey v2")
    end

    it "refuses a card's action (a person's line that may not ask), changing nothing" do
      src = install("spikey", version("v1"))
      engine = build_engine
      edit(src, version("v2", wide: true))

      expect(reload(engine, "spikey", confirm: false))
        .to include(status: :error, output: "a button doesn't reload a plugin: type /reload NAME yourself", confirm: nil)
      expect([command(engine, "/spikey"), ping(engine)]).to eq(["spikey v1", "pong v1"])
    end
  end

  describe "with other bundles and threads" do
    it "keeps the commands' listing and the hooks' order across bundles" do
      install("aaa", version("a", command: "/aaa", tool: "aaa_tool"))
      src = install("mmm", version("m1", command: "/mmm", tool: "mmm_tool"))
      install("zzz", version("z", command: "/zzz", tool: "zzz_tool"))
      engine = build_engine
      listing = engine.command_registry.listing.map { |item| item[:name] }
      tools = engine.published_tools.registered.map(&:name)
      expect(marks(engine)).to eq(%w[a m1 z])

      edit(src, version("m2", command: "/mmm", tool: "mmm_tool"))
      reload(engine, "mmm")

      expect(engine.command_registry.listing.map { |item| item[:name] }).to eq(listing)
      expect(engine.published_tools.registered.map(&:name)).to eq(tools)
      expect(marks(engine)).to eq(%w[a m2 z])
    end

    it "names :commands only when the listing changed" do
      src = install("spikey", version("v1"))
      engine = build_engine
      edit(src, version("v2"))
      expect(reload(engine, "spikey")[:changed]).to eq([])
      edit(src, version("v3", command: "/spikey-new"))
      expect(reload(engine, "spikey")[:changed]).to eq([:commands])
      expect(engine.command_registry.lookup("/spikey-new")).not_to be_nil
      expect(engine.command_registry.lookup("/spikey")).to be_nil
    end

    it "lets a hook fired from another thread during switches see one whole version" do
      src = install("spikey", version("v0", extra: "chi.on(:before_turn) { |event| (event[:marks] ||= []) << 'v0b' }"))
      engine = build_engine
      seen = []
      stop = false
      firer = Thread.new do # thread-ok: a spec's own thread, joined below
        until stop
          seen << marks(engine)
          Thread.pass
        end
      end
      begin
        (1..8).each do |n|
          edit(src, version("v#{n}", extra: "chi.on(:before_turn) { |event| (event[:marks] ||= []) << 'v#{n}b' }"))
          reload(engine, "spikey")
        end
      ensure
        stop = true
        join!(firer, "the hook firer")
      end

      expect(seen).not_to be_empty
      expect(seen.uniq.map { |pair| pair.map { |mark| mark.delete_suffix("b") }.uniq.size }.uniq).to eq([1])
    end

    it "gives a state asked from another thread during a switch the list of after it, never half of one" do
      src = install("spikey", version("v1"))
      engine = build_engine
      runtime = engine.plugin_runtime
      expect(runtime.state.first.code_hash).to eq(code_hash(version("v1")))
      reader = nil
      waited = nil
      allow(Samagotchi::Plugin::Swap).to receive(:call).and_wrap_original do |original, *args, **kwargs|
        result = original.call(*args, **kwargs)
        # Swapped, the record not yet written: the read waits. Asserted
        # after the reload (a raise here would read as a failed swap).
        reader = Thread.new { runtime.state.first.to_h } # thread-ok: a spec's own thread, joined below
        waited = reader.join(0.2)
        result
      end
      edit(src, version("v2"))
      expect(reload(engine, "spikey")[:status]).to eq(:ok)
      expect(waited).to be_nil

      row = join!(reader, "the state reader").value
      expect(row).to include(state: "running", code_hash: code_hash(version("v2")), kept: 2)
      expect(row[:origin]).to eq(kind: "dev", path: src)
    end

    it "calls ctx helpers from a reloaded command and hook, reading the state the old version wrote" do
      body = lambda do |word|
        <<~RUBY
          class Plugin
            def register(chi)
              chi.command("/note", "n") do |_args, ctx|
                path = File.join(ctx.session_dir, "state.txt")
                was = File.exist?(path) ? File.read(path) : "none"
                File.write(path, "#{word}")
                ctx.notify("#{word} saw \#{was}")
                "#{word} saw \#{was}"
              end
              chi.on(:before_turn) { |event, ctx| (event[:marks] ||= []) << "#{word} hook in \#{ctx.session_id}" }
            end
          end
        RUBY
      end
      src = install("noter", body.call("v1"))
      engine = build_engine
      engine.instance_variable_set(:@session, Struct.new(:id, :working_directory, :toolkit).new("sess-1", tmpdir, nil))
      notices = []
      allow(engine).to receive(:hook_notify) { |text, *| notices << text }
      expect(command(engine, "/note")).to eq("v1 saw none")

      edit(src, body.call("v2"))
      reload(engine, "noter")

      expect(command(engine, "/note")).to eq("v2 saw v1")
      expect(marks(engine)).to eq(["v2 hook in sess-1"])
      expect(notices).to eq(["v1 saw none", "v2 saw v1"])
    end

    it "leaves a first tool reachable under a toolkit that leaves plugin tools out" do
      src = install("spikey", version("v1", tool: nil))
      install("loaded", version("l", command: "/loaded", tool: "loaded_tool"))
      engine = build_engine
      lean = Samagotchi::Toolkit.new(name: "lean")
      expect(engine.toolkit_explained(lean).reachable).to include("loaded_tool")

      edit(src, version("v2"))
      reload(engine, "spikey")

      explained = engine.toolkit_explained(lean)
      expect(explained.reachable).to include("loaded_tool", "spikey_ping")
      expect(engine.tools.index.loaded.map(&:name)).to include("spikey_ping")
    end
  end
end
