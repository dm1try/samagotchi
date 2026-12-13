# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "json"
require "samagotchi/engine"
require "samagotchi/session_commands"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"

# Plan J1 in a real Engine: a test bundle (a bundle folder that is not
# installed) loaded into a running session with /reload NAME --from PATH,
# and what it refuses, changing nothing.
RSpec.describe "A test bundle joins a running session (/reload NAME --from PATH, not installed)" do
  let(:tmpdir) { Dir.mktmpdir("plugin-reload-join-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }
  let(:loader) { Samagotchi::Plugin::Loader }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
  end

  after { FileUtils.rm_rf(tmpdir) }

  # A plugin's data folder is under the suite's state home, not tmpdir.
  around do |example|
    FileUtils.rm_rf(Samagotchi::Paths.plugin_data_dir("probe"))
    example.run
  ensure
    FileUtils.rm_rf(Samagotchi::Paths.plugin_data_dir("probe"))
  end

  # A plugin of version +word+: a command, a tool, a before_turn hook that
  # marks the event (+raises+: raises instead), and +extra+ in #register.
  def version(word, command: "/probe", tool: "probe_ping", raises: false, extra: "", peer: nil)
    hook = raises ? "raise 'boom #{word}'" : "(event[:marks] ||= []) << '#{word}'"
    <<~RUBY
      class Plugin
        def register(chi)
          chi.command(#{command.inspect}, "probe") { |_args, _ctx| "probe #{word}" }
          chi.tool(#{tool.inspect}, "ping", params: { text: { type: "string" } }) { |_args, _ctx| "pong #{word}" }
          chi.peer(#{peer.inspect}) if #{!peer.nil?}
          chi.on(:before_turn) { |event| #{hook} }
          #{extra}
        end
      end
    RUBY
  end

  def manifest(name, source, required: false, extra: {})
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    plugin["required"] = true if required
    YAML.dump({ "name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin }.merge(extra))
  end

  def folder(path, name, source, required: false, extra: {})
    FileUtils.mkdir_p(path)
    File.write(File.join(path, "plugin.rb"), source)
    File.write(File.join(path, "manifest.yml"), manifest(name, source, required: required, extra: extra))
    path
  end

  def install(name, source)
    src = folder(File.join(tmpdir, "src-#{name}"), name, source)
    Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true).run
    src
  end

  def uninstall(name) = FileUtils.rm_rf(File.join(Samagotchi::InstalledBundles.dir, name))

  def build_engine = Samagotchi::Engine.new(client: client)

  def reload(engine, line, user_ui: true)
    output, status, changed, ask = Samagotchi::ReloadCommand.new(engine: engine).run(line, confirm: true, user_ui: user_ui)
    { output: output, status: status, changed: changed, confirm: ask }
  end

  def fire(engine)
    event = {}
    engine.instance_variable_get(:@hooks).fire(:before_turn, event)
    event[:marks]
  end

  def tools(engine) = engine.instance_variable_get(:@tools)

  def command(engine, name = "/probe") = engine.command_registry.lookup(name)&.handler&.call("")

  def code_hash(source) = Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(source)}\n")

  def short(source) = code_hash(source)[0, 8]

  def loads(name) = loader.namespace_for(name).constants.grep(/\APluginLoad/)

  def work = File.join(tmpdir, "work", "probe")

  # What the registries, the list and the state hold: a refusal leaves it as it was.
  def snapshot(engine)
    hooks = engine.instance_variable_get(:@hooks).instance_variable_get(:@bundle_hooks)
    [engine.command_registry.entries.map { |entry| [entry.name, entry.source] },
     tools(engine).registered.map { |entry| [entry.name, entry.source] },
     hooks.transform_values { |list| list.map { |hook| hook[:bundle] } },
     reload(engine, "")[:output], engine.plugin_runtime.state.map(&:to_h)]
  end

  describe "in, an edit, back" do
    it "loads a folder that is not installed: its command, tool and hook, a test bundle's row, and the way out" do
      install("alpha", version("alpha", command: "/alpha", tool: "alpha_ping"))
      engine = build_engine
      folder(work, "probe", version("A"))

      answer = reload(engine, "probe --from #{work}")
      expect(answer[:status]).to eq(:ok)
      expect(answer[:output].lines.first.chomp)
        .to eq("probe@#{short(version("A"))} is in, a test bundle from #{work}: 1 command, 1 tool, 1 hook. " \
               "/reload probe --out takes it out")
      expect(answer[:output]).to include("`chi bundle try #{work}` runs a bundle in a sandbox with a cost cap")
      expect(answer[:changed]).to include(:commands)
      expect(command(engine)).to eq("probe A")
      expect(tools(engine)["probe_ping"].source).to eq("probe")
      expect(fire(engine)).to include("A")

      record = engine.plugin_runtime.record("probe")
      expect(record.origin).to eq(Samagotchi::Plugin::Origin.new(kind: :folder, path: work))
      row = engine.plugin_runtime.state.last
      expect(row.to_h).to include(bundle: "probe", state: "running", installed: nil, reload: { can: true },
                                  origin: { kind: "folder", path: work })
      # What it brought in, by name (plan C3): the agent's `chi self plugins probe`.
      expect(row.names).to eq(commands: ["/probe"], tools: ["probe_ping"], hooks: ["before_turn"])
      expect(reload(engine, "")[:output]).to eq(<<~TEXT.chomp)
        the plugins in this worker (`/reload NAME --list` shows one's kept versions):
        - alpha@#{short(version("alpha", command: "/alpha", tool: "alpha_ping"))}, the version this worker started on
        - probe@#{short(version("A"))}, a test bundle from #{work} (not installed)
      TEXT
    end

    it "loads a new version after an edit, keeps the first: --back loads it, --list shows both" do
      engine = build_engine
      folder(work, "probe", version("A"))
      reload(engine, "probe --from #{work}")
      folder(work, "probe", version("B"))

      edit = reload(engine, "probe --from #{work}")
      expect(edit[:output]).to start_with("probe@#{short(version("B"))}, a test bundle from #{work}; was " \
                                          "#{short(version("A"))}, a test bundle from #{work}, 1 command, 1 tool, 1 hook. " \
                                          "From the next turn on.")
      expect(command(engine)).to eq("probe B")

      back = reload(engine, "probe --back")
      expect(back[:output]).to start_with("probe@#{short(version("A"))} again (a test bundle from #{work}); was #{short(version("B"))}")
      expect([command(engine), fire(engine)]).to eq(["probe A", ["A"]])
      list = reload(engine, "probe --list")[:output]
      expect(list).to include("#{short(version("A"))} running, a test bundle from #{work}")
      expect(list).to include("#{short(version("B"))} loaded, a test bundle from #{work}")
      expect(loads("probe").size).to eq(1)
    end

    it "swaps a test bundle's peer through edit, back and out, naming the dropped peer" do
      engine = build_engine
      folder(work, "probe", version("A", peer: "probe"))
      reload(engine, "probe --from #{work}")
      expect(engine.peer_registry.declared?("probe")).to be(true)

      folder(work, "probe", version("B", peer: "probe"))
      reload(engine, "probe --from #{work}")
      reload(engine, "probe --back")
      expect(engine.peer_registry.declared?("probe")).to be(true)

      out = reload(engine, "probe --out")

      expect(out[:status]).to eq(:ok)
      expect(out[:output]).to include("Peer probe is no longer declared")
      expect(out[:output]).not_to include("pairing")
      expect(engine.peer_registry.declared?("probe")).to be(false)
    end

    it "names the manifest keys a test bundle does not load, and a data folder its name already has" do
      engine = build_engine
      FileUtils.mkdir_p(Samagotchi::Paths.plugin_data_dir("probe"))
      folder(work, "probe", version("A"), extra: { "settings" => { "level" => { "type" => "string" } }, "rules" => ["r.yml"],
                                                   "memories" => [], "scripts" => {} })

      answer = reload(engine, "probe --from #{work}")[:output]
      expect(answer).to include("Its folder's manifest.yml also has rules, settings: a test bundle loads only the plugin's code.")
      expect(answer).to include("Its data folder #{Samagotchi::Paths.plugin_data_dir("probe")} is there already: it reads what " \
                                "a bundle named probe left there.")
    end

    it "says when a bundle by that name left stored secrets, never a value" do
      engine = build_engine
      secrets = File.join(Samagotchi::Paths.plugin_data_dir("probe"), "secrets")
      FileUtils.mkdir_p(File.join(secrets, ".locks"))
      folder(work, "probe", version("A"))
      expect(reload(engine, "probe --from #{work}")[:output]).not_to include("secrets")
      reload(engine, "probe --out")

      File.write(File.join(secrets, "linear"), "tok-123")
      fresh = build_engine
      answer = reload(fresh, "probe --from #{work}")[:output]
      expect(answer).to include("A bundle named probe stored secrets there too (ctx.secrets: tokens, a sign-in's): " \
                                "this one can read them.")
      expect(answer).not_to include("tok-123")
    end

    it "says nothing of a data folder its own register made" do
      engine = build_engine
      folder(work, "probe", version("A", extra: "chi.ctx.data_dir"))
      expect(reload(engine, "probe --from #{work}")[:output]).not_to include("data folder")
      expect(File.directory?(Samagotchi::Paths.plugin_data_dir("probe"))).to be true
    end

    it "forgets the start failure of a plugin by that name once a test bundle of it loads; an out restores none" do
      engine = build_engine
      failures = engine.instance_variable_get(:@plugin_failures)
      failures.add(Samagotchi::Plugin::Loader.failure_label("probe", "plugin.rb"), "SyntaxError: x", required: false)
      engine.instance_variable_set(:@guardrail_failures_announced, true)
      expect(engine.plugin_warning).to include("probe")

      expect(reload(engine, "probe --from #{folder(work, "probe", version("A"))}")[:status]).to eq(:ok)
      expect(engine.plugin_warning.to_s).not_to include("probe")
      expect(reload(engine, "probe --out")[:status]).to eq(:ok)
      expect(engine.plugin_warning.to_s).not_to include("probe")
    end

    it "says a failed build of a test bundle is not loaded, with its file's full path, and nothing changed" do
      engine = build_engine
      before = snapshot(engine)
      folder(work, "probe", "class Plugin\n  def register(chi\nend\n")

      answer = reload(engine, "probe --from #{work}")
      expect(answer[:status]).to eq(:error)
      expect(answer[:output]).to match(%r{\Aprobe not loaded: SyntaxError: .*\(#{Regexp.escape(File.realpath(work))}/plugin.rb:\d+\)\z})
      expect(snapshot(engine)).to eq(before)
      expect(loads("probe")).to be_empty
    end

    it "answers plain /reload NAME for a running test bundle with the ways it has, loading nothing" do
      engine = build_engine
      reload(engine, "probe --from #{folder(work, "probe", version("A"))}")
      answer = reload(engine, "probe")
      expect(answer[:output]).to eq("no bundle named probe is installed: probe runs as a test bundle (`/reload probe --from PATH` " \
                                    "loads a new version of it, `/reload probe --out` takes it out)")
      expect(command(engine)).to eq("probe A")
    end
  end

  describe "what it refuses, changing nothing" do
    it "refuses chi's own names before any byte of the folder is read, and the index's tools stay" do
      engine = build_engine
      before = snapshot(engine)
      allow(Samagotchi::Plugin::TrialFolder).to receive(:read).and_call_original
      %w[core index].each do |name|
        answer = reload(engine, "#{name} --from #{folder(File.join(tmpdir, name), name, version(name))}")
        expect(answer[:output]).to eq("#{name} is one of chi's own names: no plugin loads under it")
      end
      expect(Samagotchi::Plugin::TrialFolder).not_to have_received(:read)
      expect(snapshot(engine)).to eq(before)
      expect(%w[find_tools call_tool].map { |name| tools(engine).key?(name) }).to eq([true, true])
    end

    it "refuses another bundle's folder, required: true, a fail-closed hook, services, a taken name and a fallback's" do
      install("alpha", version("alpha", command: "/alpha", tool: "alpha_ping"))
      engine = build_engine
      before = snapshot(engine)
      cases = {
        folder(File.join(tmpdir, "o"), "other", version("O")) => "probe not tried: that folder is bundle other (#{tmpdir}/o)",
        folder(File.join(tmpdir, "g"), "probe", version("G"), required: true) =>
          "probe not tried: its folder's manifest.yml marks the plugin required: true (a guard)",
        folder(File.join(tmpdir, "f"), "probe", version("F", extra: "chi.on(:before_tool_call, on_error: :fail_closed) { |_e| }")) =>
          "probe not loaded: it has a fail-closed hook (a guard), which never comes in on the fly: install it and start a new session",
        folder(File.join(tmpdir, "s"), "probe", version("S", extra: "chi.init('setup') { sleep }")) =>
          "probe can't be loaded on the fly yet (it has init tasks): install it and start a new session",
        folder(File.join(tmpdir, "t"), "probe", version("T", tool: "alpha_ping")) =>
          "probe not loaded: ArgumentError: tool alpha_ping is already registered (alpha)",
        folder(File.join(tmpdir, "c"), "probe", version("C", command: "/alpha")) =>
          "probe not loaded: ArgumentError: command /alpha is already registered (alpha)",
        folder(File.join(tmpdir, "share"), "probe", version("SH", command: "/share")) =>
          "probe not loaded: command /share is already registered (core)"
      }
      cases.each do |path, words|
        answer = reload(engine, "probe --from #{path}")
        expect(answer[:status]).to eq(:error)
        expect(answer[:output]).to start_with(words)
        expect(snapshot(engine)).to eq(before)
      end
      expect(engine.command_registry.lookup("/share").fallback).not_to be_nil
      expect(loads("probe")).to be_empty
    end

    it "is refused for a sender that isn't a person at a UI, reading no byte of the folder" do
      engine = build_engine
      allow(Samagotchi::Plugin::TrialFolder).to receive(:read).and_call_original
      allow(File).to receive(:binread).and_call_original
      expect(reload(engine, "probe --from #{folder(work, "probe", version("A"))}", user_ui: false)[:output])
        .to eq(Samagotchi::ReloadCommand::REFUSED)
      expect(Samagotchi::Plugin::TrialFolder).not_to have_received(:read)
      expect(File).not_to have_received(:binread).with(File.join(work, "plugin.rb"))
      expect(engine.plugin_runtime.record("probe")).to be_nil
    end

    it "leaves a plugin from the start that was uninstalled since, a guard among them, removed for every form but " \
       "the plain one's --out (plan J2)" do
      install("gone", version("g0", command: "/gone", tool: "gone_ping"))
      guard = version("w0", command: "/warden", tool: "warden_ping", extra: "chi.on(:before_tool_call, on_error: :fail_closed) { |_e| }")
      install("warden", guard)
      engine = build_engine
      expect(engine.plugin_runtime.record("warden").guard).to be true
      %w[gone warden].each { |name| uninstall(name) }
      before = snapshot(engine)
      allow(Samagotchi::Plugin::TrialFolder).to receive(:read).and_call_original

      %w[gone warden].each do |name|
        hash = engine.plugin_runtime.record(name).code_hash
        forms = ["--from #{folder(File.join(tmpdir, "new-#{name}"), name, version("N"))}", "--back", "--to #{hash[0, 8]}",
                 "--to #{hash[0, 8]} --yes"]
        # The guard is not taken out on the fly either (gone's --out is reload_since_spec's).
        forms += ["--out", "--out --yes"] if name == "warden"
        forms.each do |form|
          answer = reload(engine, "#{name} #{form}")
          expect(answer[:output]).to start_with("#{name} was uninstalled after this session started"), "#{name} #{form}"
        end
      end
      expect(Samagotchi::Plugin::TrialFolder).not_to have_received(:read)
      expect(snapshot(engine)).to eq(before)
    end
  end

  describe "out" do
    let(:state) { File.join(tmpdir, "state") }

    # A worker's Engine on a saved session with a model reply (the note's and the trial file's place).
    def worker_engine
      engine = build_engine
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: tmpdir)
      session.messages = [{ role: "user", content: "hi" }, { role: "model", content: "hello" }]
      session.save(state_dir: state)
      engine.instance_variable_set(:@session, session)
      engine.session_state_dir = state
      engine.interface = :worker
      engine
    end

    def notes(engine)
      dir = Samagotchi::Session.session_dir(engine.session.id, state_dir: state)
      Samagotchi::SessionInbox.find_new_note_files(dir).map { |file| Samagotchi::SessionInbox.read_note(file) }
    end

    def trial_file(engine) = File.join(Samagotchi::Session.session_dir(engine.session.id, state_dir: state),
                                       Samagotchi::Plugin::StartLines::FILE)

    it "takes it out: its command, tool and hook go, no row, no record, and --back loads the version that left" do
      engine = build_engine
      reload(engine, "probe --from #{folder(work, "probe", version("A"))}")
      folder(work, "probe", version("B"))
      reload(engine, "probe --from #{work}")

      out = reload(engine, "probe --out")
      expect(out[:status]).to eq(:ok)
      expect(out[:output]).to eq("probe is out (was #{short(version("B"))}): its 1 command, 1 tool, 1 hook are gone. " \
                                 "/reload probe --back loads it again\nIts tools are no longer declared from the next turn on.")
      expect(out[:changed]).to include(:commands)
      expect([command(engine), tools(engine)["probe_ping"], fire(engine)]).to eq([nil, nil, nil])
      expect(engine.plugin_runtime.record("probe")).to be_nil
      expect(engine.plugin_runtime.state).to eq([])
      expect(reload(engine, "")[:output]).to eq("no installed bundle has a plugin")
      expect(loads("probe")).to be_empty
      list = reload(engine, "probe --list")[:output]
      expect(list).not_to include("running")
      expect(list).to include("#{short(version("B"))} loaded, a test bundle from #{work}")

      back = reload(engine, "probe --back")
      expect(back[:output]).to start_with("probe@#{short(version("B"))} is in again, a test bundle from #{work}: 1 command, 1 tool, 1 hook.")
      expect([command(engine), fire(engine)]).to eq(["probe B", ["B"]])
      expect(reload(engine, "probe --out")[:status]).to eq(:ok)
      expect(reload(engine, "probe --out")[:output]).to eq("probe is not loaded in this worker")
    end

    it "asks before a cache restart when it holds a tool, changing nothing; --out --yes applies it" do
      engine = build_engine
      reload(engine, "probe --from #{folder(work, "probe", version("A"))}")
      allow(engine).to receive_messages(history?: true, cache_restart_tokens: 41_000)
      before = snapshot(engine)

      asked = reload(engine, "probe --out")
      expect(asked[:output]).to start_with("Taking probe out (#{short(version("A"))}) drops probe_ping.")
      expect(asked[:confirm].line).to eq("/reload probe --out --yes")
      expect([asked[:confirm].title, asked[:confirm].button]).to eq(["Take probe out?", "Take out"])
      expect(snapshot(engine)).to eq(before)

      done = reload(engine, "probe --out --yes")
      expect(done[:output]).to start_with("probe is out (was #{short(version("A"))})")
      expect(done[:output]).to end_with("Its tools are no longer declared from the next turn on; the prompt cache restarts once.")
      expect(command(engine)).to be_nil
    end

    it "is refused for a sender that isn't a person at a UI, taking nothing out" do
      engine = build_engine
      reload(engine, "probe --from #{folder(work, "probe", version("A"))}")
      before = snapshot(engine)
      expect(reload(engine, "probe --out", user_ui: false)[:output]).to eq(Samagotchi::ReloadCommand::REFUSED)
      expect(reload(engine, "probe --out --yes", user_ui: false)[:output]).to eq(Samagotchi::ReloadCommand::REFUSED)
      expect(snapshot(engine)).to eq(before)
    end

    it "refuses an installed bundle, saying which way is left" do
      install("spikey", version("v0", command: "/spikey", tool: "spikey_ping"))
      engine = build_engine
      expect(reload(engine, "spikey --out")[:output]).to start_with("spikey is installed: chi bundle uninstall spikey, then restart the session")
      reload(engine, "spikey --from #{folder(File.join(tmpdir, "sp"), "spikey", version("A", command: "/spikey", tool: "spikey_ping"))}")
      before = snapshot(engine)
      expect(reload(engine, "spikey --out")[:output]).to eq("spikey is installed: `/reload spikey` loads the installed one")
      expect(snapshot(engine)).to eq(before)
    end

    it "gives core's /share back when a trial that took it, uninstalled since, is taken out" do
      install("sharer", version("v0", command: "/share", tool: "sharer_ping"))
      engine = build_engine
      reload(engine, "sharer --from #{folder(File.join(tmpdir, "sh"), "sharer", version("A", command: "/share", tool: "sharer_ping"))}")
      uninstall("sharer")
      expect(command(engine, "/share")).to eq("probe A")

      expect(reload(engine, "sharer --out")[:status]).to eq(:ok)
      expect(engine.command_registry.lookup("/share")&.fallback).to be_a(String)
    end

    it "gives core's /share back when the next test version no longer has it (J1's --from)" do
      install("sharer", version("v0", command: "/share", tool: "sharer_ping"))
      engine = build_engine
      reload(engine, "sharer --from #{folder(File.join(tmpdir, "sh"), "sharer", version("A", command: "/share", tool: "sharer_ping"))}")
      uninstall("sharer")

      answer = reload(engine, "sharer --from #{folder(File.join(tmpdir, "sh2"), "sharer", version("B", command: "/sharer", tool: "sharer_ping"))}")
      expect(answer[:status]).to eq(:ok)
      expect(command(engine, "/sharer")).to eq("probe B")
      expect(engine.command_registry.lookup("/share")&.fallback).to be_a(String)
    end

    it "gives core's /share back on a plain --back to a start version without it" do
      install("sharer", version("v0", command: "/sharer", tool: "sharer_ping"))
      engine = build_engine
      reload(engine, "sharer --from #{folder(File.join(tmpdir, "sh"), "sharer", version("A", command: "/share", tool: "sharer_ping"))}")
      expect(command(engine, "/share")).to eq("probe A")

      expect(reload(engine, "sharer --back")[:status]).to eq(:ok)
      expect(command(engine, "/sharer")).to eq("probe v0")
      expect(engine.command_registry.lookup("/share")&.fallback).to be_a(String)
    end

    it "leaves every registry as it was when a step raises half way, and the bundle still runs" do
      engine = build_engine
      reload(engine, "probe --from #{folder(work, "probe", version("A"))}")
      before = snapshot(engine)
      allow(engine.instance_variable_get(:@hooks)).to receive(:swap_bundle).and_raise(RuntimeError, "hooks broke")

      answer = reload(engine, "probe --out")
      expect(answer[:output]).to start_with("probe not taken out: RuntimeError: hooks broke; still running #{short(version("A"))}")
      expect(snapshot(engine)).to eq(before)
      expect([command(engine), engine.plugin_runtime.runs?("probe", engine.plugin_runtime.record("probe").namespace)]).to eq(["probe A", true])
    end

    it "keeps no class of an old load over 50 ins and outs" do
      engine = build_engine
      50.times do |i|
        reload(engine, "probe --from #{folder(work, "probe", version("S#{i % 5}"))}")
        reload(engine, "probe --out")
      end
      expect(loads("probe")).to be_empty
      expect(engine.plugin_runtime.versions.list("probe").size).to eq(5)
      expect(engine.plugin_runtime.versions.running("probe")).to be_nil
    end

    it "shows no line for a hook of the load that was taken out failing late" do
      engine = build_engine
      reload(engine, "probe --from #{folder(work, "probe", version("A", raises: true))}")
      hook = engine.instance_variable_get(:@hooks).instance_variable_get(:@bundle_hooks)[:before_turn].find { |h| h[:bundle] == "probe" }
      reload(engine, "probe --out")

      hook[:proc].call({})
      expect(engine.instance_variable_get(:@hook_routes).hook_failures_message).to be_nil
      expect(engine.plugin_runtime.versions.list("probe").first.failure).not_to be_nil # the documented limit: its version is marked
    end

    it "asks before coming in with a tool; the apply lines load and take out; each writes its note, as switches" do
      engine = worker_engine
      asked = reload(engine, "probe --from #{folder(work, "probe", version("A"))}")
      expect(asked[:confirm].line).to eq("/reload probe --to #{short(version("A"))} --yes")
      expect(notes(engine)).to eq([])
      came = reload(engine, "probe --to #{short(version("A"))} --yes")[:output]
      expect(came).to start_with("probe@#{short(version("A"))} is in, a test bundle from #{work}: 1 command, 1 tool, 1 hook.")
      expect(came).to include("`chi bundle try #{work}` runs a bundle in a sandbox") # the apply line's answer says it too
      expect(JSON.parse(File.read(trial_file(engine)))["bundles"].keys).to eq(["probe"])
      expect(reload(engine, "probe --out")[:confirm].line).to eq("/reload probe --out --yes")
      out = reload(engine, "probe --out --yes")[:output]

      expect(notes(engine).map { |note| note[:text] })
        .to eq(["#{came}\n#{Samagotchi::Plugin::ReloadWords::SWITCH_NOTE}", "#{out}\n#{Samagotchi::Plugin::ReloadWords::OUT_NOTE}"])
      expect(notes(engine).map { |note| Samagotchi::Plugin::ReloadWords.switch_note_bundle(note[:text]) }).to eq(%w[probe probe])
      expect(File.exist?(trial_file(engine))).to be false
    end
  end

  describe "the words after it" do
    let(:state) { File.join(tmpdir, "state") }

    def session_engine(session)
      engine = build_engine
      engine.instance_variable_set(:@session, session)
      engine.session_state_dir = state
      engine
    end

    it "offers --back and the way out after a test bundle's hook fails, never the installed one" do
      engine = build_engine
      reload(engine, "probe --from #{folder(work, "probe", version("A"))}")
      folder(work, "probe", version("B", raises: true))
      reload(engine, "probe --from #{work}")
      fire(engine)
      expect(engine.instance_variable_get(:@hook_routes).hook_failures_message)
        .to end_with("probe@#{short(version("B", raises: true))} is marked failed: `/reload probe --back` loads " \
                     "#{short(version("A"))}; `/reload probe --out` takes it out")
    end

    it "keeps a session whose toolkit adds a test tool working after an out and in the next worker" do
      require "samagotchi/toolkit_command"
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: tmpdir)
      engine = session_engine(session)
      reload(engine, "probe --from #{folder(work, "probe", version("A"))}")
      toolkit = Samagotchi::ToolkitCommand.new(engine: engine, save: ->(_s) {})
      expect(toolkit.run("lean", confirm: false)[1]).to be(true)
      expect(engine.toolkit_explained.declared.map(&:name)).not_to include("probe_ping")
      expect(toolkit.run("add probe_ping", confirm: false)[1]).to be(true)
      expect(engine.toolkit_explained.declared.map(&:name)).to include("probe_ping")

      expect(reload(engine, "probe --out")[:status]).to eq(:ok)
      expect(engine.toolkit_explained.declared.map(&:name)).not_to include("probe_ping")
      later = session_engine(session)
      expect(later.toolkit_explained.declared.map(&:name)).not_to include("probe_ping")
    end

    it "says the one line in the next worker, which lists the bundle no more" do
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: tmpdir)
      session.save(state_dir: state)
      first = session_engine(session)
      reload(first, "probe --from #{folder(work, "probe", version("A"))}")

      second = session_engine(session)
      allow(second).to receive(:announce).and_call_original
      second.announce_load_events!
      line = "probe (a test bundle, #{short(version("A"))}) ran until its worker left; it is not loaded now"
      expect(second).to have_received(:announce).with(hash_including(label: "plugins", message: line)).once
      expect(second.plugin_warning).to include(line)
      expect(reload(second, "")[:output]).to eq("no installed bundle has a plugin")
      expect(second.plugin_runtime.record("probe")).to be_nil
    end
  end
end
