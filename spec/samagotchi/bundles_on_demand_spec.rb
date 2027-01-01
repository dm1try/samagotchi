# frozen_string_literal: true

require "spec_helper"
require "digest"
require "fileutils"
require "tmpdir"
require "yaml"
require "samagotchi/composer_route"
require "samagotchi/engine"
require "samagotchi/memory_bundle/installer"
require "samagotchi/on_demand_command"
require "samagotchi/reload_command"
require "samagotchi/self_report"
require "samagotchi/session_bundles"
require "samagotchi/session_commands"
require "samagotchi/session_manager"
require "samagotchi/terminal_ui"
require "samagotchi/terminal_ui/attached_loop"
require "samagotchi/tools/delegate"
require "samagotchi/worker"
require_relative "../support/recording_surface"

# Bundles on demand in a real Engine: what config.yml's bundle.on_demand
# leaves out of a session, and what /bundle NAME brings in for good.
RSpec.describe "Bundles on demand" do
  let(:tmpdir) { Dir.mktmpdir("bundles-on-demand-") }
  let(:state_dir) { File.join(tmpdir, "sessions") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  before { FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir) }

  after { FileUtils.rm_rf(tmpdir) }

  def shipped(name)
    source = File.expand_path("../../lib/samagotchi/bundles/#{name}", __dir__)
    Samagotchi::MemoryBundle::Installer.new(source: source, name: name, scope: "system", strict: true).run
  end

  # A bundle of the spec's own: a plugin, its memories, more manifest keys.
  def install(name, source, memories: {}, plugin: {}, force: false, **keys)
    src = File.join(tmpdir, "src-#{name}")
    FileUtils.mkdir_p(src)
    File.write(File.join(src, "plugin.rb"), source)
    memories.each { |file, text| File.write(File.join(src, file), text) }
    manifest = { "name" => name, "version" => "1.0.0",
                 "files" => memories.transform_values { |text| "sha256:#{Digest::SHA256.hexdigest(text)}" },
                 "plugin" => { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }.merge(plugin) }
    File.write(File.join(src, "manifest.yml"), YAML.dump(manifest.merge(keys.transform_keys(&:to_s))))
    Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true, force: force).run
  end

  def command_plugin(word) = "class Plugin\n  def register(chi)\n    chi.command('/#{word}', '#{word}') { |args, _c| \"#{word} ran \#{args}\" }\n  end\nend\n"

  def on_demand(*names) = config("bundle" => { "on_demand" => names })

  def config(data) = File.write(Samagotchi::ConfigFile.global_path, YAML.dump(data))

  # A new session as spawn_session fills it.
  def new_session(setup: Samagotchi::SessionSetup.new)
    session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: tmpdir, setup: setup)
    session.bundles_out = Samagotchi::SessionBundles.configured if setup.bundles_out.nil?
    session.save(state_dir: state_dir)
    session
  end

  # As Worker#build_engine: the session's own list decides.
  def engine_for(session, **)
    engine = Samagotchi::Engine.new(client: client, bundles: Samagotchi::SessionBundles.of(session),
                                    memories: session.preloaded_memory_names, muted_memories: session.muted_memory_names, **)
    engine.interface = :worker
    engine.session_state_dir = state_dir
    engine.instance_variable_set(:@state_dir, state_dir)
    engine.session = session
    engine
  end

  def reread(session) = Samagotchi::Session.load(session.id, state_dir: state_dir)

  def restarted(session) = engine_for(reread(session))

  # A line a person sent from a UI (the worker's own SessionCommands).
  def run(engine, line, user_ui: true, **)
    Samagotchi::SessionCommands.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine), default_model: nil,
                                    registry: engine.command_registry).run(line, user_ui: user_ui, **)
  end

  def read_memory(engine, name)
    engine.instance_variable_get(:@tool_host).dispatch_tool_call({ name: "memory_read", content: name }).to_s
  end

  def tool_names(engine) = engine.tools.registered.map(&:name)

  # The tool list as a request carries it.
  def declared(engine) = JSON.generate(engine.tools.entries.map(&:schema))

  def handler(engine, name) = engine.command_registry.lookup(name)

  describe "the session's list" do
    it "is nothing without config: the prompt, the tools and the session file are what they were" do
      shipped("btw")
      session = new_session
      expect(session.bundles_out).to be_nil.or eq([])
      expect(JSON.parse(File.read(File.join(state_dir, "#{session.id}.json")))).not_to have_key("bundles_out")

      plain = Samagotchi::Engine.new(client: client)
      plain.interface = :worker
      plain.session = session
      engine = engine_for(session)
      expect(engine.system_prompt.b).to eq(plain.system_prompt.b)
      expect(declared(engine)).to eq(declared(plain))
      expect(engine.command_registry.listing).to eq(plain.command_registry.listing)
    end

    it "is taken at creation and stays whatever config says later, in a restart, a continue and a fork" do
      %w[one two].each { |name| install(name, command_plugin(name)) }
      on_demand("one")
      session = new_session
      expect(session.bundles_out).to eq(["one"])

      on_demand("two")
      expect(restarted(session).session_bundles.out).to eq(["one"])
      expect(Samagotchi::SessionSetup.of(reread(session)).bundles_out).to eq(["one"])
      expect(Samagotchi::SessionSetup.of(reread(session), forked: true).bundles_out).to eq(["one"])
    end

    it "leaves a session from before the feature, or one that started with nothing out, with every bundle" do
      install("one", command_plugin("one"))
      session = new_session
      on_demand("one")

      expect(Samagotchi::SessionSetup.of(reread(session)).bundles_out).to eq([])
      engine = restarted(session)
      expect(engine.session_bundles).to be_none
      expect(handler(engine, "/one").source).to eq("one")
    end

    it "leaves out several at once, with a bundle installed after the start in, and drops one that is gone" do
      %w[one two three].each { |name| install(name, command_plugin(name)) }
      on_demand("one", "two", "ghost")
      session = new_session
      expect(session.bundles_out).to eq(%w[one two])
      FileUtils.rm_rf(File.join(Samagotchi::InstalledBundles.dir, "two"))
      install("late", command_plugin("late"))

      engine = restarted(session)
      expect(engine.session_bundles.out).to eq(["one"])
      expect(handler(engine, "/three").source).to eq("three")
      expect(handler(engine, "/late").source).to eq("late")
      expect(handler(engine, "/one")&.source).not_to eq("one")
      expect(handler(engine, "/two")).to be_nil
    end

    it "takes a --bundle and a --set's bundle off config's list" do
      %w[one two three].each { |name| install(name, command_plugin(name)) }
      on_demand("one", "two", "three")
      settings = Samagotchi::SessionConfig::Settings.new(bundles: { "two" => { "cap" => 1 } })
      expect(Samagotchi::SessionSetup.from_request(bundles: ["one"], settings: settings).bundles_out).to eq(["three"])
      expect(Samagotchi::SessionSetup.from_request(bundles: ["one, two,three"]).bundles_out).to eq([])
      expect(Samagotchi::SessionSetup.from_request(settings: nil).bundles_out).to be_nil
      expect { Samagotchi::SessionBundles.check!(["one,nope"]) }
        .to raise_error(Samagotchi::SessionBundles::Unknown, "no bundle named nope is installed")
    end
  end

  # The real starts, not this spec's own copies of them (new_session, engine_for).
  describe "every way a session starts" do
    before do
      install("notes", command_plugin("notes"))
      allow(Process).to receive_messages(spawn: 12_345, detach: nil)
    end

    def spawned(**) = Samagotchi::SessionManager.spawn_session(prompt: nil, client_id: nil, model_name: "Gemma-4B-it", working_directory: tmpdir, state_dir: state_dir, **)

    it "spawn_session fills the list from config" do
      expect(spawned.bundles_out).to be_nil
      on_demand("notes")
      expect(reread(spawned).bundles_out).to eq(["notes"])
      expect(spawned(setup: Samagotchi::SessionSetup.new(bundles_out: [])).bundles_out).to be_nil
    end

    it "a worker's Engine leaves out the session's own list, whatever config says" do
      session = new_session(setup: Samagotchi::SessionSetup.new(bundles_out: ["notes"]))
      worker = Samagotchi::Worker.new(session_id: session.id, state_dir: state_dir, session_dir: Samagotchi::Session.session_dir(session.id, state_dir: state_dir))
      worker.instance_variable_set(:@session, reread(session))
      expect(worker.send(:build_engine).session_bundles.out).to eq(["notes"])
    end

    it "a one-shot leaves out config's list, with --resume the session's" do
      on_demand("notes")
      one_shot = ->(**given) { Samagotchi::TerminalUI.new(client: client, prompt: "hi", **given) }
      ui = one_shot.call
      expect(ui.engine.session_bundles.out).to eq(["notes"])
      expect(ui.new_session_setup.bundles_out).to eq(["notes"])
      expect(one_shot.call(bundles: ["notes"]).engine.session_bundles).to be_none

      allow(Samagotchi::Session).to receive(:default_state_dir).and_return(state_dir)
      kept = new_session
      config({})
      expect(one_shot.call(session_id: kept.id).engine.session_bundles.out).to eq(["notes"])
    end
  end

  describe "a toolkit of an out bundle" do
    before do
      shipped("coordinator")
      install("notes", command_plugin("notes"))
      on_demand("coordinator", "notes")
      allow(Process).to receive_messages(spawn: 12_345, detach: nil)
    end

    def delegated(parent_engine, **given)
      peers = Samagotchi::Engine::PeerView.new(parent_engine)
      out = Samagotchi::Tools::Delegate.call("build it", wait: false, peers: peers, **given)
      id = out[/^session: (\S+)/, 1] or raise out
      Samagotchi::Session.load(id, state_dir: state_dir)
    end

    it "comes into a delegate child whose parent has it, named or as config's toolkit.child, and nothing else does" do
      engine = engine_for(new_session)
      expect(run(engine, "/bundle coordinator").status).to eq(:ok)
      child = delegated(engine, toolkit: "coding")
      expect(child.bundles_out).to eq(["notes"])
      expect(delegated(engine).bundles_out).to eq(%w[coordinator notes])
      built = engine_for(child)
      expect(built.resolved_toolkit(child)).to have_attributes(name: "coding", fallback: nil, prompt: include("Be concise"))

      config("bundle" => { "on_demand" => %w[coordinator notes] },
             "toolkit" => { "child" => "mine", "kits" => { "mine" => { "base" => "coding", "remove" => ["edit"] } } })
      based = engine_for(new_session(setup: Samagotchi::SessionSetup.new(bundles_out: ["notes"])))
      expect(delegated(based).bundles_out).to eq(["notes"])
    end

    it "declares everything where its bundle can't be known, and the warning names what is out" do
      engine = engine_for(new_session(setup: Samagotchi::SessionSetup.new(toolkit: Samagotchi::Toolkit.new(name: "coordinator"))))
      events = []
      engine.instance_variable_get(:@toolkit_binding).apply!(engine.session, ->(event) { events << event })
      hint = "Out of this session: coordinator, notes (/bundle NAME loads one, --bundle NAME starts a session with it)"
      expect(events.map { |event| event[:message] })
        .to eq(["coordinator: no toolkit named coordinator; this session declares every tool (full) until it resolves. #{hint}"])
      expect(run(engine, "/toolkit coding").output).to end_with(". #{hint}")
    end
  end

  describe "bundles a delegate call names (bundles:)" do
    before do
      shipped("coordinator")
      %w[notes wiki].each { |name| install(name, command_plugin(name)) }
      on_demand("coordinator", "notes", "wiki")
      allow(Process).to receive_messages(spawn: 12_345, detach: nil)
    end

    let(:parent_engine) { engine_for(new_session) }

    def delegate(engine = parent_engine, **given)
      Samagotchi::Tools::Delegate.call("build it", wait: false, peers: Samagotchi::Engine::PeerView.new(engine), **given)
    end

    def child_of(out) = Samagotchi::Session.load(out[/^session: (\S+)/, 1] || raise(out), state_dir: state_dir)

    def session_count = Dir.glob(File.join(state_dir, "*.json")).size

    it "are in the child, off its saved list and loaded by its Engine; the parent keeps its own list" do
      out = delegate(bundles: " notes, wiki ")
      expect(out).to start_with("session: ")
      child = child_of(out)
      expect(child.bundles_out).to eq(["coordinator"])
      built = engine_for(child)
      expect(run(built, "/notes x").output).to eq("notes ran x")
      expect(built.session_bundles.out).to eq(["coordinator"])
      expect(reread(parent_engine.session).bundles_out).to eq(%w[coordinator notes wiki])

      expect(child_of(delegate(bundles: ["notes"])).bundles_out).to eq(%w[coordinator wiki])
      expect(child_of(delegate(bundles: " ")).bundles_out).to eq(%w[coordinator notes wiki])
    end

    it "come beside the toolkit's own when the parent has the toolkit's bundle" do
      expect(run(parent_engine, "/bundle coordinator").status).to eq(:ok)
      child = child_of(delegate(toolkit: "coding", bundles: "coordinator,notes"))
      expect(child.bundles_out).to eq(["wiki"])
      expect(child_of(delegate(toolkit: "coding", bundles: "notes")).bundles_out).to eq(["wiki"])
      expect(engine_for(child).resolved_toolkit(child)).to have_attributes(name: "coding", fallback: nil)
    end

    it "don't make the toolkit of a bundle that is out of the parent known: refused, saying why, and no child starts" do
      parent_engine
      expect { @out = delegate(toolkit: "coding", bundles: "coordinator") }.not_to(change { session_count })
      expect(@out).to match(/\AError: no toolkit named coding \(toolkits: .*\)\. A toolkit of a bundle that is out of this session \(coordinator\) can't be named here\z/)
      run(parent_engine, "/bundle coordinator")
      expect(delegate(toolkit: "nope", bundles: "coordinator")).to match(/\AError: no toolkit named nope \(toolkits: [^)]*\)\z/)
    end

    it "start no child when one isn't installed" do
      parent_engine
      expect { @out = delegate(bundles: "notes, ../wiki") }.not_to(change { session_count })
      expect(@out).to eq("Error: no bundle named ../wiki is installed")
      expect(delegate(bundles: "nope")).to eq("Error: no bundle named nope is installed")
    end

    it "say nothing about one that is in anyway: config lists nothing, or it has no plugin" do
      shipped("guardrails")
      expect(delegate(bundles: "guardrails")).to start_with("session: ")
      config({})
      out = delegate(bundles: "notes")
      expect(out).to start_with("session: ")
      expect(child_of(out).bundles_out).to be_nil.or eq([])
    end

    it "give a warning for one chi won't load; the child still starts" do
      standing = Samagotchi::InstalledBundles.standing("notes")
      plugin = Samagotchi::InstalledBundles::Dir.new(name: "notes").plugin_files(standing.record).first.last
      File.write(plugin, "# changed\n", mode: "a")
      out = delegate(bundles: "notes,wiki")
      expect(out).to match(/\AWarning: the child starts without the bundle notes: bundle notes's .* differs from the installed one \(reinstall the bundle\)\nsession: /)
      expect(run(engine_for(child_of(out)), "/wiki x").output).to eq("wiki ran x")
    end
  end

  describe "an out bundle" do
    before do
      install("notes", command_plugin("notes"), memories: { "notes_how.md" => "how to take notes\n" })
      on_demand("notes")
    end

    it "is not loaded, and its memory is in no prompt and not read, in words of its own; the session's mutes stay the user's" do
      session = new_session
      engine = engine_for(session)
      expect(engine.system_prompt).not_to include("notes_how")
      expect(read_memory(engine, "notes_how")).to include("out of this session").and include("/bundle notes")
      expect(engine.muted_memory_names).to eq([])
      expect(reread(session).muted_memory_names).to eq([])
    end

    it "hides a capitalized bundle memory by either spelling and drops its index line" do
      install("capital", command_plugin("capital"), memories: { "Skill_Foo.md" => "skill body\n" })
      on_demand("notes", "capital")
      engine = engine_for(new_session)

      expect(engine.session_bundles.memory_names).to include("Skill_Foo")
      %w[Skill_Foo skill_foo].each do |name|
        expect(read_memory(engine, name)).to include("belongs to the bundle capital")
      end
      expect(read_memory(engine, "")).not_to include("- **Skill_Foo**")
    end

    it "answers its command with how to load it, with text after it too, so nothing goes to the model" do
      engine = engine_for(new_session)
      ["/notes", "/notes what was said?"].each do |line|
        expect(engine.command_registry.command?(line)).to be(true), line
        reply = run(engine, line)
        expect(reply.output).to eq("/notes: the bundle notes is out of this session: /bundle notes loads it. Nothing was sent.")
        expect(reply.status).to eq(:error)
      end
      expect(engine.command_registry.completions(:attached)).not_to include("/notes")
      expect(engine.command_registry.unknown_command_hint("/nots"))
        .to end_with("/help lists the commands. Out of this session: notes (/bundle NAME loads one).")
    end

    it "offers the load with its command's answer, in full and without the words after it; the offered line loads it" do
      engine = engine_for(new_session)
      reply = run(engine, "/notes hunter2")
      expect(reply.confirm.to_h).to eq(
        line: "/bundle notes", text: reply.output, title: "Load notes?", button: "Load",
        body: "The bundle notes is out of this session: /bundle notes loads it, for the rest of the session. Nothing was sent."
      )
      expect(reply.to_h.inspect).not_to include("hunter2")
      expect(run(engine, reply.confirm.line).status).to eq(:ok)
      expect(run(engine, "/notes x")).to have_attributes(output: "notes ran x", confirm: nil)
    end

    it "puts the offered line in the input of the terminal that typed the command, no other's" do
      reply = run(engine_for(new_session), "/notes what?")
      event = JSON.parse(JSON.generate(type: :command_ran, command_id: "c1", client_id: "tui:1", line: "/notes", status: "error", anytime: true,
                                       output: reply.output, changed: [], confirm: reply.confirm.to_h))
      prefilled = %w[tui:1 tui:2].map do |client_id|
        reader = double("reader", prefill: true)
        loop = Samagotchi::TerminalUI::AttachedLoop.new(client: instance_double(Samagotchi::BridgeClient, session_id: "s-1"),
                                                        screen: RecordingSurface.new(columns: 80), client_id: client_id)
        loop.instance_variable_set(:@reader, reader)
        loop.handle_event(event)
        reader
      end
      expect(prefilled.first).to have_received(:prefill).once.with("/bundle notes")
      expect(prefilled.last).not_to have_received(:prefill)
    end

    it "stays a stand-in in the terminal's copy of the list, and in the list of a session with no worker" do
      session = new_session
      worker = JSON.parse(JSON.generate(engine_for(session).command_registry.listing), symbolize_names: true)
      idle = Samagotchi::SessionCommandCatalog.idle_listing(Samagotchi::SessionBundles.of(session))
      [worker, idle].each do |listing|
        expect(listing.find { |item| item[:name] == "/notes" }).to include(out: "notes")
        terminal = Samagotchi::Commands::Registry.from_listing(listing, base: Samagotchi::SessionCommandCatalog.builtin_registry)
        expect(Samagotchi::ComposerRoute.call("/notes what?", running: false, registry: terminal).kind).to eq(:command)
        expect(terminal.completions(:attached)).not_to include("/notes")
        expect(terminal.out_bundles).to eq(["notes"])
      end
    end

    it "is listed by a bare /bundle, by chi self plugins and by /reload as out, not as installed later" do
      engine = engine_for(new_session)
      expect(run(engine, "/bundle").output).to eq("out of this session (`/bundle NAME` loads one):\n- notes")
      expect(run(engine, "/reload").output).to include("- notes: out of this session (`/bundle notes` loads it)")
      row = engine.plugin_runtime.state.find { |one| one.bundle == "notes" }
      expect(row).to have_attributes(state: "not_loaded", out: true)
      report = Samagotchi::SelfReport::Plugins
      said = report.send(:row_head, JSON.parse(JSON.generate(row.to_wire)))
      expect(said).to eq("notes: out of this session (config.yml's bundle.on_demand when it was created)")
    end

    it "is brought in by /bundle NAME: command, memory and saved list, in a restarted worker too" do
      session = new_session
      engine = engine_for(session)
      reply = run(engine, "/bundle notes")
      expect(reply.status).to eq(:ok)
      expect(reply.output).to match(/\Anotes@\h{8} is in this session from now on, the installed version: 1 command\./)
      expect(reply.output).not_to include("installed after")
      expect(reply.output).not_to include("settings wait")
      expect(reply.changed).to include(:commands)
      expect(run(engine, "/notes x").output).to eq("notes ran x")
      expect(read_memory(engine, "notes_how")).to include("how to take notes")
      expect(Array(reread(session).bundles_out)).to eq([])
      expect(run(engine, "/bundle").output).to eq("no bundle is out of this session")
      expect(run(engine, "/bundle notes").output).to start_with("notes is in this session already")
      expect(handler(restarted(session), "/notes").source).to eq("notes")
    end

    it "comes in through /reload NAME all the same" do
      session = new_session
      engine = engine_for(session)
      expect(run(engine, "/reload notes").output).to include("is in this session from now on")
      expect(Array(reread(session).bundles_out)).to eq([])
    end

    it "keeps the words after its command out of sight, as the bundle's own private command would" do
      expect(engine_for(new_session).command_registry.private_args?("/notes hunter2")).to be(true)
    end

    it "leaves a word it shares with another out bundle to that one when it comes in" do
      ask = [{ "name" => "ask", "on" => "answer", "label" => "Ask", "command" => "/ask about {turn}" }]
      %w[one two].each { |name| install(name, command_plugin(name), message_actions: ask) }
      on_demand("one", "two")
      engine = engine_for(new_session)
      expect(run(engine, "/ask x").output).to include("/bundle one loads it")
      run(engine, "/bundle one")
      expect(run(engine, "/ask x").output).to include("/bundle two loads it")
      run(engine, "/bundle two")
      expect(engine.command_registry.command?("/ask x")).to be(false)
      expect(engine.command_registry.out_bundles).to eq([])
    end

    it "gives its word to a test bundle that wants it" do
      engine = engine_for(new_session)
      folder = File.join(tmpdir, "trial")
      FileUtils.mkdir_p(folder)
      source = command_plugin("notes")
      File.write(File.join(folder, "plugin.rb"), source)
      File.write(File.join(folder, "manifest.yml"), YAML.dump(
        "name" => "trial", "version" => "1.0.0", "files" => {},
        "plugin" => { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
      ))
      expect(run(engine, "/reload trial --from #{folder}").status).to eq(:ok)
      expect(run(engine, "/notes x").output).to eq("notes ran x")
      expect(run(engine, "/bundle notes").status).to eq(:error)
      run(engine, "/reload trial --out")
      expect(run(engine, "/notes x").output).to include("/bundle notes loads it")
    end

    it "keeps a memory that a bundle in the session installed too" do
      install("other", command_plugin("other"), memories: { "notes_how.md" => "how to take notes\n" }, force: true)
      expect(Samagotchi::InstalledBundles.standing("notes").record.files).to include("notes_how.md")
      expect(read_memory(engine_for(new_session), "notes_how")).to include("how to take notes")
    end

    it "that became a guard since says to restart this session, which loads it" do
      session = new_session
      engine = engine_for(session)
      hook = "class Plugin\n  def register(chi)\n    chi.on(:before_tool_call, on_error: :fail_closed) { |_e| nil }\n  end\nend\n"
      { hook => {}, command_plugin("notes") => { "required" => true } }.each do |source, plugin|
        install("notes", source, plugin: plugin)
        expect(run(engine, "/bundle notes").output)
          .to end_with("which only a start loads: restart the session (chi sessions restart #{session.id[0, 8]}) to load it")
        expect(restarted(session).session_bundles).to be_none
      end
    end

    it "stays out when the load fails, or when no person at a UI asks" do
      session = new_session
      engine = engine_for(session)
      { { user_ui: false } => :REFUSED, { confirm: false } => :CARD_REFUSED }.each do |sender, words|
        reply = run(engine, "/bundle notes", **sender)
        expect([reply.output, reply.status]).to eq([Samagotchi::OnDemandCommand.const_get(words), :error])
      end
      File.write(File.join(Samagotchi::InstalledBundles.dir, "notes", "plugin", "plugin.rb"), "raise 'no'\n")
      expect(run(engine, "/bundle notes").status).to eq(:error)
      expect(engine.session_bundles.out).to eq(["notes"])
      expect(reread(session).bundles_out).to eq(["notes"])
    end

    it "asks before a cache restart for a preloaded memory of it, and the prompt holds it after the yes" do
      session = new_session(setup: Samagotchi::SessionSetup.new(preloaded_memory_names: ["notes_how"]))
      engine = engine_for(session)
      expect(engine.system_prompt).not_to include("how to take notes")
      allow(engine).to receive_messages(history?: true, cache_restart_tokens: 41_000, cache_restart_cached: nil, cache_restart_price: nil)

      asked = run(engine, "/bundle notes")
      expect(asked.confirm&.line).to match(%r{\A/reload notes --to \h{8} --yes\z})
      expect(engine.session_bundles.out).to eq(["notes"])
      expect(run(engine, asked.confirm.line).output).to include("is in this session from now on")
      expect(engine.system_prompt).to include("how to take notes")
      expect(restarted(session).system_prompt.b).to eq(engine.system_prompt.b)
    end
  end

  it "asks before a cache restart for a model note of the bundle that is for this session's model, and for no other" do
    install("mine", command_plugin("mine"), memories: { "model_notes_mine.md" => "models: gemma*\nAnswer in rhymes.\n" })
    install("else", command_plugin("else"), memories: { "model_notes_else.md" => "models: qwen*\nAnswer in prose.\n" })
    on_demand("mine", "else")
    session = new_session
    engine = engine_for(session)
    expect(engine.system_prompt).not_to include("rhymes")
    allow(engine).to receive_messages(history?: true, cache_restart_tokens: 41_000, cache_restart_cached: nil, cache_restart_price: nil)

    expect(run(engine, "/bundle else")).to have_attributes(status: :ok, confirm: nil)
    asked = run(engine, "/bundle mine")
    expect(asked.confirm&.line).to match(%r{\A/reload mine --to \h{8} --yes\z})
    run(engine, asked.confirm.line)
    expect(engine.system_prompt).to include("Answer in rhymes.")
    expect(restarted(session).system_prompt.b).to eq(engine.system_prompt.b)
  end

  # What the prompt cache needs: the restarted worker sends what the
  # running one sends after the load.
  describe "after a load, a restarted worker" do
    { "btw" => [], "knowledge" => %w[knowledge_search], "inline-widgets" => [] }.each do |name, tools|
      it "builds the same prompt bytes and tool list as the running one (#{name})" do
        shipped(name)
        on_demand(name)
        session = new_session
        engine = engine_for(session)
        before = engine.system_prompt
        expect(tool_names(engine)).not_to include(*tools) if tools.any?

        expect(run(engine, "/bundle #{name}").status).to eq(:ok)
        session.save(state_dir: state_dir)
        running = engine.system_prompt
        again = restarted(session)
        expect(tool_names(again) & tools).to eq(tools)
        expect(again.system_prompt.b).to eq(running.b)
        expect(declared(again)).to eq(declared(engine))
        expect(running == before).to eq(name == "btw")
      end
    end

    # A load that changes no tool and no prompt text rebuilds nothing: the
    # index line waits, in the restarted worker as a note (MemoryListPart).
    it "keeps the prompt as sent when only the memory index would change" do
      install("notes", command_plugin("notes"), memories: { "notes_how.md" => "how to take notes\n" })
      on_demand("notes")
      session = new_session
      engine = engine_for(session)
      sent = engine.system_prompt
      session.messages = [{ role: "system", content: sent }, { role: "user", content: "hi" }]
      expect(run(engine, "/bundle notes").output).to include("the prompt's memory index lists them after a restart, or sooner")
      session.save(state_dir: state_dir)
      expect(engine.system_prompt.b).to eq(sent.b)
      again = restarted(session)
      expect(again.system_prompt.b).to eq(sent.b)
      expect(read_memory(again, "notes_how")).to include("how to take notes")
    end

    it "builds the same with two loaded in the other order" do
      %w[inline-widgets knowledge].each { |name| shipped(name) }
      on_demand("inline-widgets", "knowledge")
      session = new_session
      engine = engine_for(session)
      %w[knowledge inline-widgets].each { |name| expect(run(engine, "/bundle #{name}").status).to eq(:ok) }
      again = restarted(session)
      expect(again.system_prompt.b).to eq(engine.system_prompt.b)
      expect(declared(again)).to eq(declared(engine))
    end
  end

  describe "a bundle that always loads" do
    let(:hook) { "class Plugin\n  def register(chi)\n    chi.on(:before_tool_call, on_error: :fail_closed) { |_e| nil }\n  end\nend\n" }

    def why(name) = Samagotchi::SessionBundles.refusal(name)

    it "is refused in config's list with one line each, and loads though a saved list names it" do
      install("guarding", command_plugin("guarding"), guard: true)
      install("needed", command_plugin("needed"), plugin: { "required" => true })
      install("closed", hook)
      on_demand("guarding", "needed", "closed", "ghost")

      expect(Samagotchi::SessionBundles.config_warnings).to eq([
        "config.yml bundle.on_demand: guarding: it guards the session (guard: true), so it is always loaded",
        "config.yml bundle.on_demand: needed: its plugin is required (required: true), so it is always loaded",
        "config.yml bundle.on_demand: closed: it has a fail-closed hook, so it is always loaded",
        "config.yml bundle.on_demand: ghost: no bundle with that name is installed"
      ])
      session = new_session
      expect(Array(session.bundles_out)).to eq([])

      session.bundles_out = %w[guarding needed closed]
      engine = engine_for(session)
      expect(engine.session_bundles).to be_none
      expect(handler(engine, "/guarding").source).to eq("guarding")
      expect(handler(engine, "/needed").source).to eq("needed")
    end

    it "is each shipped guard, mcp and participants; btw, coordinator and knowledge may be on demand" do
      names = Dir[File.expand_path("../../lib/samagotchi/bundles/*/manifest.yml", __dir__)].map { |path| File.basename(File.dirname(path)) }
      names.each { |name| shipped(name) }
      with_plugin = names.select { |name| Samagotchi::InstalledBundles.standing(name).record.plugin }
      expect(with_plugin.select { |name| why(name) })
        .to include("cost-cap", "loop-guard", "mcp", "participants", "slow-commands", "work-cap")
      %w[btw coordinator knowledge].each { |name| expect(why(name)).to be_nil, name }
      (names - with_plugin).each { |name| expect(why(name)).to start_with("it has no plugin") }
    end

    # chi can't tell a guard by an ordinary hook that denies: guard: true says it.
    it "is a guard that only denies in an ordinary hook once its manifest says guard: true, not before" do
      deny = "class Plugin\n  def register(chi)\n    chi.on(:before_tool_call) { |e| e.deny!('no') }\n  end\nend\n"
      install("denies", deny)
      expect(why("denies")).to be_nil
      install("denies", deny, guard: true)
      expect(why("denies")).to eq("it guards the session (guard: true), so it is always loaded")
    end

    it "is one whose installed manifest chi can't check, and its words name no API" do
      install("notes", command_plugin("notes"))
      File.write(File.join(Samagotchi::InstalledBundles.dir, "notes", "manifest.yml"), "name: notes\n")
      expect(why("notes")).to include("can't check its installed manifest").and end_with("so it is always loaded")
      %w[mcp participants].each { |name| shipped(name) }
      expect([why("mcp"), why("participants")]).to all(include("from a session's start").or(include("at a session's start")))
      expect([why("mcp"), why("participants")].join).not_to include("chi.")
    end
  end

  it "says nothing of a judgment setting while its bundle is out" do
    install("notes", command_plugin("notes"))
    config("bundle" => { "on_demand" => ["notes"] }, "system_one" => { "judgments" => { "notes.pick" => { "mode" => "off" } } })
    warned = []
    allow(Samagotchi::Log).to receive(:warn) { |*args, **fields| warned << [args, fields].inspect }
    allow(Samagotchi::ConfigFile).to receive(:warn_once) { |line| warned << line }
    session = new_session
    engine_for(session)
    expect(warned.grep(/notes\.pick/)).to eq([])
    session.bundles_out = nil
    engine_for(session)
    expect(warned.grep(/notes\.pick/)).not_to eq([])
  end

  it "warns once of a wrong shape, and lists nothing then" do
    problems = ->(data) { Samagotchi::Config.validate_yaml_sections(data) }
    usage = "bundle: takes only on_demand:, a list of bundles ([btw, mermaid])"
    { { "btw" => true, "mermaid" => nil } =>
        "config: unknown key 'bundle.btw': #{usage}; a bundle's settings go under bundles:",
      ["btw"] => "config: 'bundle' must be a mapping; ignored: #{usage}",
      { "on_demand" => { "btw" => true } } => "config: 'bundle.on_demand' must be a list of bundles ([btw, mermaid]); ignored" }
      .each do |value, line|
        expect(problems.call({ "bundle" => value })).to eq([line])
        config("bundle" => value)
        expect(Samagotchi::ConfigFile.bundles_on_demand).to eq([])
      end
    expect(problems.call({ "bundle" => { "on_demand" => ["btw"] } })).to eq([])
  end
end
