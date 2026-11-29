# frozen_string_literal: true

require "spec_helper"
require "samagotchi/self_report"
require "samagotchi/engine"
require_relative "support/fake_provider_server"

RSpec.describe Samagotchi::SelfReport do
  let(:tmp) { Dir.mktmpdir("self-report") }
  let(:config_home) { File.join(tmp, "config") }
  let(:bundles_dir) { File.join(config_home, "samagotchi", "memories", ".bundles") }
  let(:env) { { "XDG_CONFIG_HOME" => config_home, "XDG_STATE_HOME" => File.join(tmp, "state"), "HOME" => tmp } }
  # chi self's one server call (the served model's /props GET) answers
  # nothing unless a spec says otherwise.
  let(:props_answer) { nil }
  # ...and no chi web answers, unless a spec says otherwise.
  let(:web_info) { nil }

  def write_config(yaml)
    FileUtils.mkdir_p(File.join(config_home, "samagotchi"))
    File.write(File.join(config_home, "samagotchi", "config.yml"), yaml)
  end

  def field(name)
    described_class.fields(env: env).to_h.fetch(name)
  end

  before do
    info = -> { web_info }
    allow(Samagotchi::LiveVersions).to receive(:web_info) { info.call }
    probed = []
    @probed = probed
    answer = -> { props_answer }
    allow_any_instance_of(Samagotchi::Client).to receive(:server_props) do |_client, model: nil|
      probed << model
      answer.call
    end
    # A local chat host's /models probe answers nothing unless a spec says
    # otherwise (no real network in specs).
    allow_any_instance_of(Samagotchi::LLM::HTTP).to receive(:fetch).and_raise(Errno::ECONNREFUSED)
  end

  around { |example| with_env("XDG_CONFIG_HOME" => config_home) { example.run } }

  after { FileUtils.remove_entry(tmp) }

  it "reports the version and the source dir this code runs from" do
    expect(field("version")).to start_with(Samagotchi::VERSION)
    # The kind is the source dir's own (a copy without .git is a "directory");
    # .install_kind below checks each kind.
    root = File.expand_path("../", __dir__)
    expect(field("source")).to eq("#{root} (#{described_class.install_kind(root)})")
  end

  describe "the chi home and project env rows" do
    let(:home_path) { File.join(config_home, "samagotchi", "home.json") }
    let(:gems) { File.join(tmp, "gems") }

    def write_home(ruby)
      FileUtils.mkdir_p(File.join(gems, "specifications"))
      File.write(File.join(gems, "specifications", "samagotchi-9.9.9.gemspec"), "")
      Samagotchi::ChiHome.write!(Samagotchi::ChiHome::Record.new(ruby: ruby, gem_home: gems, gem_path: gems, mise: nil,
                                                                 set_at: "t", set_by_version: "9.9.9"), path: home_path)
    end

    it "says none without home.json" do
      expect(field("home")).to eq("none (chi home set records one)")
    end

    it "names the home's ruby and newest chi, and whether this chi runs on it" do
      write_home(RbConfig.ruby)
      expect(field("home")).to eq("#{RbConfig.ruby} (chi 9.9.9); this chi is a source checkout")
      allow(Samagotchi::InstalledGem).to receive(:spec).and_return(Gem::Specification.new { |s| s.name = "samagotchi" })
      expect(field("home")).to eq("#{RbConfig.ruby} (chi 9.9.9); this chi runs on #{RbConfig.ruby}")
    end

    it "says when this chi runs on the home's Ruby and gems but isn't the home's newest chi" do
      allow(Samagotchi::InstalledGem).to receive(:spec).and_return(Gem::Specification.new { |s| s.name = "samagotchi" })
      write_home(RbConfig.ruby)
      # The home's gem dir is this process's (running_here?); its newest chi 9.9.9 is in gem_path.
      home = Samagotchi::ChiHome.read(path: home_path)
      Samagotchi::ChiHome.write!(home.with(gem_home: Gem.dir), path: home_path)
      expect(field("home")).to eq("#{RbConfig.ruby} (chi 9.9.9); this chi is #{Samagotchi::VERSION}")
    end

    it "says why a recorded home can't be used" do
      write_home(File.join(tmp, "gone", "ruby"))
      expect(field("home")).to eq("#{File.join(tmp, "gone", "ruby")} (unusable: home ruby missing: #{File.join(tmp, "gone", "ruby")})")
    end

    it "reads the project env from the worker's marker" do
      expect(field("project env")).to eq("- (not run by a session's worker)")
      env["SAMAGOTCHI_PROJECT_ENV"] = "mise:/p/bin/ruby"
      expect(field("project env")).to eq("mise (ruby /p/bin/ruby)")
      env["SAMAGOTCHI_PROJECT_ENV"] = "none:mise_failed"
      expect(field("project env")).to eq("none (mise_failed)")
    end
  end

  it "resolves config and sessions from the XDG env it is given" do
    write_config("default:\n  model: spec-model\n")
    expect(field("config")).to eq(File.join(config_home, "samagotchi", "config.yml"))
    expect(field("sessions")).to eq(File.join(tmp, "state", "samagotchi", "sessions"))
  end

  it "names the debug log next to the sessions dir, or says it is off" do
    expect(field("log")).to eq(File.join(tmp, "state", "samagotchi", "samagotchi.log"))
    allow(Samagotchi::Config).to receive(:get).and_call_original
    allow(Samagotchi::Config).to receive(:get).with("log.disable").and_return(true)
    expect(field("log")).to eq("(disabled: log.disable)")
  end

  it "resolves the memory dirs from the XDG env it is given" do
    memories = File.join(config_home, "samagotchi", "memories")
    expect(field("memories")).to eq(memories)
    expect(field("project memories")).to eq(File.join(memories, "projects", Samagotchi::MemoryPaths.project_key))
  end

  it "sizes both memory indexes as the prompt carries them, marking one over memory.index_warn_tokens" do
    memories = File.join(config_home, "samagotchi", "memories")
    project = File.join(memories, "projects", Samagotchi::MemoryPaths.project_key)
    FileUtils.mkdir_p(project)
    system_index = "- **a** · 9 B · 2026-10-08 · #{"x" * 4000}\n- **b** · 9 B\n"
    File.write(File.join(memories, "index.md"), system_index)
    File.write(File.join(project, "index.md"), "- **p** · 3 B · tip\n")
    expect((system_index.length / 4.0).ceil).to eq(1011)
    expect(field("memory index")).to eq("system ~1.0k tokens (2 lines), project ~5 tokens (1 line)")
    with_env("SAMAGOTCHI_MEMORY_INDEX_WARN_TOKENS" => "1000") do
      expect(field("memory index")).to eq("system ~1.0k tokens (2 lines, over 1000), project ~5 tokens (1 line)")
    end
  end

  describe "big memories" do
    let(:memories) { File.join(config_home, "samagotchi", "memories") }
    let(:project) { File.join(memories, "projects", Samagotchi::MemoryPaths.project_key) }

    before { FileUtils.mkdir_p(project) }

    def memory(dir, name, chars) = File.write(File.join(dir, "#{name}.md"), "m" * chars)

    it "says none when no memory is over memory.entry_warn_tokens" do
      memory(memories, "small", 100)
      memory(memories, "exactly", 20_000)
      expect(field("big memories")).to eq("none")
    end

    it "lists the ones over, both scopes, largest first, with their scope" do
      memory(memories, "sys_big", 24_000)
      memory(project, "proj_big", 28_000)
      expect(field("big memories")).to eq("proj_big ~7.0k tokens (project), sys_big ~6.0k tokens (system)")
      with_env("SAMAGOTCHI_MEMORY_ENTRY_WARN_TOKENS" => "6500") { expect(field("big memories")).to eq("proj_big ~7.0k tokens (project)") }
      with_env("SAMAGOTCHI_MEMORY_ENTRY_WARN_TOKENS" => "0") { expect(field("big memories")).to eq("off (memory.entry_warn_tokens 0)") }
    end

    it "shows 5 and then how many more" do
      7.times { |i| memory(memories, "m#{i}", 30_000 - (i * 400)) }
      shown = field("big memories")
      expect(shown.split(", ").map { |part| part[/\Am\d/] || part }).to eq(["m0", "m1", "m2", "m3", "m4", "+2 more"])
    end

    it "tags a bundle's memory with the bundle" do
      memory(memories, "owned", 24_000)
      FileUtils.mkdir_p(File.join(bundles_dir, "samagotchi-system"))
      File.write(File.join(bundles_dir, "samagotchi-system", "manifest.json"),
                 JSON.generate("name" => "samagotchi-system", "version" => "1", "files" => { "owned.md" => {} }))
      expect(field("big memories")).to eq("owned ~6.0k tokens (system, from samagotchi-system)")
    end

    it "leaves out the index, overlays, model notes, hidden and archived files and .bundles" do
      memory(memories, "base", 24_000)
      memory(memories, "base.qwen", 24_000)
      memory(memories, "index", 24_000)
      memory(memories, "model_notes_x", 24_000)
      memory(memories, ".hidden", 24_000)
      File.write(File.join(memories, "index.md.backup"), "m" * 24_000)
      FileUtils.mkdir_p(File.join(memories, "archived"))
      memory(File.join(memories, "archived"), "old", 24_000)
      FileUtils.mkdir_p(File.join(bundles_dir, "b"))
      memory(File.join(bundles_dir, "b"), "kept", 24_000)
      expect(field("big memories")).to eq("base ~6.0k tokens (system)")
    end

    it "names a scope it can't read and still lists the other" do
      memory(memories, "sys_big", 24_000)
      memory(project, "proj_big", 24_000)
      allow(File).to receive(:read).and_call_original
      allow(File).to receive(:read).with(a_string_including("proj_big"), encoding: "UTF-8").and_raise(Errno::EACCES)
      expect(field("big memories")).to eq("sys_big ~6.0k tokens (system), (project memories unreadable: Permission denied)")
    end
  end

  describe "chi web" do
    it "says it isn't running" do
      expect(field("chi web")).to eq("not running on port 4567")
    end

    context "when one runs on this machine only" do
      let(:web_info) { { "app" => "chi-web", "lan" => nil } }

      it { expect(field("chi web")).to eq("on 127.0.0.1:4567 (this machine only)") }
    end

    context "when one runs on the LAN" do
      let(:web_info) { { "app" => "chi-web", "lan" => "192.168.1.55" } }

      it "names the address, probing 127.0.0.1 even with web.host lan" do
        allow(Samagotchi::Config).to receive(:get).and_call_original
        allow(Samagotchi::Config).to receive(:get).with("web.host").and_return("lan")
        allow(Samagotchi::Config).to receive(:get).with("web.port").and_return(4999)

        expect(field("chi web")).to eq("LAN on 192.168.1.55:4999 (and 127.0.0.1)")
        expect(Samagotchi::LiveVersions).to have_received(:web_info).with("127.0.0.1", 4999, timeout: 0.3)
      end
    end

    context "when one was started with --port" do
      before do
        Samagotchi::Web::Running.record(port: 4999, path: Samagotchi::Web::Running.path(env: env))
        allow(Samagotchi::LiveVersions).to receive(:web_info).with(anything, 4999, timeout: 0.3)
                                                             .and_return({ "app" => "chi-web", "lan" => nil })
        allow(Samagotchi::LiveVersions).to receive(:web_info).with(anything, 4567, timeout: 0.3).and_return(nil)
      end

      it "finds it on the port it recorded, not config's" do
        expect(field("chi web")).to eq("on 127.0.0.1:4999 (this machine only)")
      end

      it "names config's port when the recorded one has gone (a chi web killed hard)" do
        allow(Samagotchi::LiveVersions).to receive(:web_info).with(anything, 4999, timeout: 0.3).and_return(nil)

        expect(field("chi web")).to eq("not running on port 4567")
      end
    end
  end

  describe "desktop" do
    let(:plist) { File.join(tmp, "Applications", "Chi Helper.app", "Contents", "Info.plist") }

    def install_helper(version)
      FileUtils.mkdir_p(File.dirname(plist))
      File.write(plist, "<key>CFBundleShortVersionString</key>\n<string>#{version}</string>")
    end

    # The helper itself is macOS-only; these read its plist, which works anywhere.
    before { allow(Samagotchi::Desktop).to receive(:supported?).and_return(true) }

    it "says not installed" do
      expect(field("desktop")).to eq("not installed")
    end

    it "says the helper matches this chi" do
      install_helper(Samagotchi::VERSION)
      expect(field("desktop")).to eq("#{Samagotchi::VERSION} (matches)")
    end

    it "says chi update when the helper is another version built from other sources" do
      install_helper("0.0.1")
      expect(field("desktop")).to eq("0.0.1 (chi is #{Samagotchi::VERSION}: chi update)")
    end

    it "says an older helper is up to date when its sources are unchanged" do
      install_helper("0.0.1")
      helper = Samagotchi::Desktop::MacOS.new(env: { "HOME" => tmp })
      FileUtils.mkdir_p(File.dirname(helper.launch_path))
      File.write(helper.launch_path, JSON.generate("version" => "0.0.1", "argv" => [RbConfig.ruby], "sources_sha" => helper.sources_sha))
      expect(field("desktop")).to eq("0.0.1 (up to date for chi #{Samagotchi::VERSION})")
    end

    it "says macOS only elsewhere" do
      allow(Samagotchi::Desktop).to receive(:supported?).and_return(false)
      expect(field("desktop")).to eq("- (macOS only)")
    end
  end

  it "flags a missing config file" do
    expect(field("config")).to end_with("config.yml (missing)")
  end

  it "reports the hooks dir from config, expanding ~ against HOME" do
    write_config("hooks:\n  hooks_dir: \"~/my_hooks/\"\n")
    expect(field("hooks dir")).to eq(File.join(tmp, "my_hooks/"))
  end

  it "falls back to the hooks dir next to config.yml" do
    expect(field("hooks dir")).to eq(File.join(config_home, "samagotchi/hooks/"))
  end

  it "names the host's API key variable and whether it is set, never the key" do
    write_config("hosts:\n  fw:\n    url: https://api.example.test/v1\n    api: openai\n    api_key_env: EXAMPLE_KEY\n")
    allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("fw:m")

    expect(field("api key")).to eq("EXAMPLE_KEY (unset)")
    env["EXAMPLE_KEY"] = "sk-secret"
    expect(field("api key")).to eq("EXAMPLE_KEY (set)")
    expect(described_class.text(env: env)).not_to include("sk-secret")
    expect(field("host")).to eq("fw https://api.example.test/v1 as m")
  end

  it "says when the host's key comes from the Keychain" do
    write_config("hosts:\n  fw:\n    url: https://api.example.test/v1\n    api: openai\n    api_key_env: EXAMPLE_KEY\n")
    allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("fw:m")
    Samagotchi::HostKeys.keychain = Struct.new(:key) { def read(name) = (key if name == "EXAMPLE_KEY") }.new("sk-keychain")

    expect(field("api key")).to eq("EXAMPLE_KEY (keychain)")
    expect(described_class.text(env: env)).not_to include("sk-keychain")
  end

  it "shows no API key variable for a local host" do
    write_config("hosts:\n  main:\n    host: 10.0.0.5\n    port: 8081\n")
    allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("spec-model")

    expect(field("api key")).to eq("-")
  end

  it "reports the fallback context window and its source (the server's own window wins at runtime)" do
    expect(field("context window")).to eq("256000 (default; the server's n_ctx wins at runtime)")

    write_config("context:\n  window_tokens: 64000\n")
    expect(field("context window")).to eq("64000 (config; the server's n_ctx wins at runtime)")

    env["SAMAGOTCHI_CONTEXT_WINDOW_TOKENS"] = "32000"
    expect(field("context window")).to eq("32000 (env; the server's n_ctx wins at runtime)")
  end

  it "reports the current model's own window, else its host's, over the global one, and says which" do
    allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("spec-model")
    write_config("hosts:\n  main:\n    host: 10.0.0.5\n    window_tokens: 48000\n" \
                 "models:\n  spec-model:\n    window_tokens: 96000\ncontext:\n  window_tokens: 64000\n")
    expect(field("context window")).to eq("96000 (models: spec-model; the server's n_ctx wins at runtime)")

    write_config("hosts:\n  main:\n    host: 10.0.0.5\n    window_tokens: 48000\ncontext:\n  window_tokens: 64000\n")
    expect(field("context window")).to eq("48000 (hosts.main; the server's n_ctx wins at runtime)")

    write_config("hosts:\n  main:\n    host: 10.0.0.5\ncontext:\n  window_tokens: 64000\n")
    expect(field("context window")).to eq("64000 (config; the server's n_ctx wins at runtime)")
  end

  it "reports the configured model with its host" do
    write_config("hosts:\n  main:\n    host: 10.0.0.5\n    port: 8081\n")
    allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("spec-model")
    expect(field("model")).to eq("spec-model (default)")
    expect(field("host")).to eq("main 10.0.0.5:8081")
  end

  describe "the session's model (SAMAGOTCHI_SESSION_MODEL, set for execute children)" do
    let(:two_hosts) do
      "hosts:\n  main:\n    host: 10.0.0.5\n    port: 8081\n  " \
        "splash:\n    host: 10.0.0.6\n    port: 8082\n    api: openai\n"
    end

    before do
      write_config(two_hosts)
      allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("main:spec-model")
    end

    it "labels the default outside a session" do
      expect(field("model")).to eq("main:spec-model (default)")
    end

    it "names this session's model, with the default, and derived rows follow it" do
      env.merge!("SAMAGOTCHI_SESSION_MODEL" => "splash:Qwen3.8-27B", "SAMAGOTCHI_PARENT_SESSION" => "abcd1234ef")

      expect(field("model")).to eq("splash:Qwen3.8-27B (this session abcd1234; default main:spec-model)")
      expect(field("host")).to eq("splash 10.0.0.6:8082 as Qwen3.8-27B")
      expect(field("loop")).to eq("chat (api: openai)")
      expect(field("served model")).to eq("down (the server didn't answer; is it running?)")
      expect(@probed).to eq([])
    end

    it "names a Messages host's dialect on the loop line" do
      write_config("#{two_hosts}  fw:\n    url: https://fw.example.test/inference\n    api: anthropic\n    dialect: fireworks\n")
      env.merge!("SAMAGOTCHI_SESSION_MODEL" => "fw:kimi", "SAMAGOTCHI_PARENT_SESSION" => "abcd1234ef")

      expect(field("loop")).to eq("chat (api: anthropic, dialect: fireworks)")
    end

    it "says when the session runs the default" do
      env.merge!("SAMAGOTCHI_SESSION_MODEL" => "main:spec-model", "SAMAGOTCHI_PARENT_SESSION" => "abcd1234ef")
      expect(field("model")).to eq("main:spec-model (this session abcd1234, the default)")
    end

    it "leaves out the session id when there is none (a run without a session)" do
      env.merge!("SAMAGOTCHI_SESSION_MODEL" => "splash:Qwen3.8-27B", "SAMAGOTCHI_PARENT_SESSION" => "chi")
      expect(field("model")).to eq("splash:Qwen3.8-27B (this session; default main:spec-model)")
    end

    it "names the memory overlay key of the model it reports" do
      expect(field("model key")).to eq("spec-model")
      env["SAMAGOTCHI_SESSION_MODEL"] = "splash:Qwen3.8-27B"
      expect(field("model key")).to eq("qwen3-8-27b")
    end

    it "names the model notes the model's prompt loads, without the session's muted ones, none when none match" do
      memories = File.join(config_home, "samagotchi", "memories")
      FileUtils.mkdir_p(memories)
      File.write(File.join(memories, "model_notes_qwen.md"), "models: qwen3*\nQWEN HABITS\n")
      File.write(File.join(memories, "model_notes_spec.md"), "models: spec-*\nSPEC\n")
      expect(field("model notes")).to eq("model_notes_spec (system, 4 chars)")

      env["SAMAGOTCHI_SESSION_MODEL"] = "splash:Qwen3.8-27B"
      expect(field("model notes")).to eq("model_notes_qwen (system, 11 chars)")

      session = Samagotchi::Session.new_session(mode: "assist", model_name: "splash:Qwen3.8-27B", working_directory: tmp,
                                                setup: Samagotchi::SessionSetup.new(muted_memory_names: ["model_notes_qwen"]))
      session.save(state_dir: Samagotchi::Session.default_state_dir(env: env))
      env["SAMAGOTCHI_PARENT_SESSION"] = session.id
      expect(field("model notes")).to eq("none")
    end

    it "names a note's fallback overlay when the session's model was typed as an alias, as the Engine does" do
      write_config("hosts:\n  main:\n    host: 10.0.0.5\n    port: 8081\nmodel_aliases:\n  fast: main:small\n")
      allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("main:small")
      memories = File.join(config_home, "samagotchi", "memories")
      FileUtils.mkdir_p(memories)
      File.write(File.join(memories, "model_notes_alias.md"), "models: small*\nSPEC\n")
      File.write(File.join(memories, "model_notes_alias.fast.md"), "Alias guidance.\n")
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "main:small", model_typed: "fast",
                                                working_directory: tmp)
      session.save(state_dir: Samagotchi::Session.default_state_dir(env: env))
      env["SAMAGOTCHI_SESSION_MODEL"] = "main:small"
      env["SAMAGOTCHI_PARENT_SESSION"] = session.id

      engine = Samagotchi::Engine.new(host_registry: Samagotchi::HostRegistry.new(env: env),
                                      model_name: "main:small", model_typed: "fast", plugins: false)

      expect(engine.model_key).to eq("small")
      expect(field("model notes")).to eq(Samagotchi::PromptNote.text(engine.prompt_notes))
      # The row counts the base note *and* the typed alias's overlay (the
      # base alone would be "SPEC".length).
      expect(field("model notes")).to eq("model_notes_alias (system, #{engine.model_notes.first.chars} chars)")
      expect(engine.model_notes.first.chars).to be > "SPEC".length
      expect(engine.model_notes.first.body).to include("Alias guidance.")
    end

    it "gives no size warning for a large model note (the prompt's build does)" do
      memories = File.join(config_home, "samagotchi", "memories")
      FileUtils.mkdir_p(memories)
      File.write(File.join(memories, "model_notes_big.md"), "models: spec-*\n#{"x" * 3_100}\n")
      expect(Samagotchi::Log).not_to receive(:warn).with(:memory, "model_notes_large", anything)
      expect(field("model notes")).to eq("model_notes_big (system, 3100 chars)")
    end

    it "puts the model key right after the model row" do
      labels = described_class.fields(env: env).map(&:first)
      expect(labels[labels.index("model") + 1]).to eq("model key")
    end

    it "keeps chi self --model on the default (what a new session starts on)" do
      env["SAMAGOTCHI_SESSION_MODEL"] = "splash:Qwen3.8-27B"
      expect(described_class.model_ref_name(env: env)).to eq("main:spec-model")
    end
  end

  describe "the served model row (one short /props probe)" do
    before { allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("spec-model") }

    def props(body) = Samagotchi::Client::ServerProps.new(body: body, status: :ok)

    context "when llama.cpp serves another model than configured" do
      let(:props_answer) { props("model_alias" => "ornith-1.5") }

      it "names it, and the configured one it answers for" do
        write_config("hosts:\n  main:\n    host: 10.0.0.5\n    port: 8081\n")

        expect(field("served model")).to eq("ornith-1.5 (not spec-model: the server serves its own model)")
        expect(@probed).to eq(["spec-model"])
      end

      it "names it alone when the host's models: entry expects it (served:)" do
        write_config("hosts:\n  main:\n    host: 10.0.0.5\n    port: 8081\n    models:\n      spec-model: {served: [ornith-1.5]}\n")

        expect(field("served model")).to eq("ornith-1.5")
      end
    end

    context "when it serves the configured model" do
      let(:props_answer) { props("model_alias" => "spec-model") }

      it "names it alone" do
        write_config("hosts:\n  main:\n    host: 10.0.0.5\n    port: 8081\n")
        expect(field("served model")).to eq("spec-model")
      end
    end

    context "when the server doesn't answer" do
      let(:props_answer) { Samagotchi::Client::ServerProps.new(body: nil, status: :network_error) }

      it "asks whether it is running" do
        write_config("hosts:\n  main:\n    host: 10.0.0.5\n    port: 8081\n")
        expect(field("served model")).to eq("unknown (the server didn't answer; is it running?)")
      end
    end

    context "when the server answers /props with an error" do
      let(:props_answer) { Samagotchi::Client::ServerProps.new(body: nil, status: :http_error) }

      it "says the server reports it per turn (a server without /props, as the engine reads it)" do
        write_config("hosts:\n  main:\n    host: 10.0.0.5\n    port: 8081\n")
        expect(field("served model")).to eq("reported per turn (the server has no /props)")
      end
    end

    context "when /props answers without a model" do
      let(:props_answer) { props({}) }

      it "says it had no answer there" do
        write_config("hosts:\n  main:\n    host: 10.0.0.5\n    port: 8081\n")
        expect(field("served model")).to eq("unknown (no answer from the server's /props)")
      end
    end

    it "probes a local chat host's /models instead of /props" do
      write_config("hosts:\n  main:\n    host: 10.0.0.5\n    port: 8082\n    api: openai\n")

      expect(field("served model")).to eq("down (the server didn't answer; is it running?)")
      expect(@probed).to eq([])
    end

    it "doesn't probe a remote host" do
      write_config("hosts:\n  or:\n    url: https://openrouter.ai/api/v1\n    api: openai\n    api_key_env: OR_KEY\n")

      expect(field("served model")).to eq("reported per turn (remote host)")
      expect(@probed).to eq([])
    end
  end

  describe "the served model row for a local chat host (api: openai)" do
    around { |example| FakeProviderServer.without_webmock { example.run } }

    let(:server) { FakeProviderServer.start }

    before do
      allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("spec-model")
      allow_any_instance_of(Samagotchi::LLM::HTTP).to receive(:fetch).and_call_original
      write_config("hosts:\n  main:\n    host: 127.0.0.1\n    port: #{server.port}\n    api: openai\n")
    end

    after { server.stop }

    # A local chat host has no /props: chi self lists its models through
    # its own adapter (LLM::Adapters), with the native probe's short
    # timeouts and one attempt.
    def serve_models(status: 200, json: nil, body: nil)
      server.enqueue("/v1/models", status: status, json: json, body: body)
    end

    it "reports up with the ids it serves" do
      serve_models(json: { data: [{ id: "spec-model" }, { id: "other" }] })

      expect(field("served model")).to eq("up: spec-model, other")
    end

    it "lists through its own adapter for the host, with the probe's timeouts and no retry" do
      allow(Samagotchi::LLM::Adapters).to receive(:for).and_call_original
      serve_models(json: { data: [{ id: "spec-model" }] })

      field("served model")

      expect(Samagotchi::LLM::Adapters).to have_received(:for)
        .with(having_attributes(name: "main"), open_timeout: Samagotchi::Client::CONTEXT_WINDOW_PROBE_OPEN_TIMEOUT,
                                               timeout: Samagotchi::Client::CONTEXT_WINDOW_PROBE_READ_TIMEOUT,
                                               retries: false, env: env)
      expect(server.requests.map(&:path)).to eq(["/v1/models"])
    end

    it "names what a served model runs on now, after one listing the later rows read too" do
      allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("main:served")
      server.default("/v1/models", json: { data: [{ id: "spec-model" }] })

      fields = described_class.fields(env: env).to_h
      expect(fields["model"]).to eq("main:served → spec-model (default)")
      expect(fields["model key"]).to eq(Samagotchi::ModelOverlay.key_for("spec-model"))
      expect(fields["served model"]).to eq("up: spec-model")
    end

    it "says why a served model can't run on a host listing several" do
      allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("main:served")
      server.default("/v1/models", json: { data: [{ id: "a" }, { id: "b" }] })

      expect(field("model")).to eq("main:served (host main lists 2 models (a, b)) (default)")
    end

    it "marks the configured model when the list doesn't have it" do
      serve_models(json: { data: [{ id: "other" }] })

      expect(field("served model")).to eq("up: other (not spec-model)")
    end

    it "reports down when the server doesn't answer" do
      server.stop
      expect(field("served model")).to eq("down (the server didn't answer; is it running?)")
    end

    it "reports down with the status on an error response, asked once" do
      serve_models(status: 500, body: "boom")

      expect(field("served model")).to eq("down (HTTP 500)")
      expect(server.requests.size).to eq(1)
    end

    it "reports down with the status when a 3xx answers (a proxy's login page), not up" do
      serve_models(status: 302, body: "<html>login</html>")

      expect(field("served model")).to eq("down (HTTP 302)")
    end

    it "says up with no models when the list is empty or unreadable" do
      serve_models(json: { data: [] })
      expect(field("served model")).to eq("up (no models listed)")

      serve_models(body: "not json")
      expect(field("served model")).to eq("up (no models listed)")
    end
  end

  describe "the thinking row" do
    before { allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("spec-model") }

    it "shows the model's level with where it came from, default without one" do
      write_config("hosts:\n  main:\n    host: 10.0.0.5\n    thinking: low\nmodels:\n  spec-model:\n    thinking: off\n")
      expect(field("thinking")).to eq("off (models: spec-model)")

      write_config("hosts:\n  main:\n    host: 10.0.0.5\n    thinking: low\n")
      expect(field("thinking")).to eq("low (hosts.main)")

      write_config("hosts:\n  main:\n    host: 10.0.0.5\n")
      expect(field("thinking")).to eq("default")
    end

    it "puts the session's own level first in a session's commands (SAMAGOTCHI_SESSION_THINKING), not outside one" do
      write_config("hosts:\n  main:\n    host: 10.0.0.5\n    thinking: low\n")
      env["SAMAGOTCHI_SESSION_THINKING"] = "high"
      expect(field("thinking")).to eq("low (hosts.main)")

      env["SAMAGOTCHI_SESSION_MODEL"] = "main:spec-model"
      expect(field("thinking")).to eq("high (session)")
    end

    it "finds models: under the model an alias points at, as a turn does" do
      write_config("hosts:\n  main:\n    host: 10.0.0.5\nmodel_aliases:\n  fast: org/Fast-1\n" \
                   "models:\n  org/fast-1:\n    thinking: off\n")
      allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("fast")

      expect(field("thinking")).to eq("off (models: org/fast-1)")
    end
  end

  describe "the reasoning history row" do
    before { allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("spec-model") }

    it "shows a chat model's level with where it came from, turn by default, and the native loop's own" do
      write_config("hosts:\n  main:\n    host: 10.0.0.5\n    api: openai\n    reasoning_history: all\n" \
                   "models:\n  spec-model:\n    reasoning_history: drop\n")
      expect(field("reasoning history")).to eq("drop (models: spec-model)")

      write_config("hosts:\n  main:\n    host: 10.0.0.5\n    api: openai\n")
      expect(field("reasoning history")).to eq("turn (default)")

      write_config("hosts:\n  main:\n    host: 10.0.0.5\n")
      expect(field("reasoning history")).to eq("native loop: the running turn's, always")
    end

    it "puts the session's own level first in a session's commands (SAMAGOTCHI_SESSION_REASONING_HISTORY), not outside one" do
      write_config("hosts:\n  main:\n    host: 10.0.0.5\n    api: openai\n    reasoning_history: drop\n")
      env["SAMAGOTCHI_SESSION_REASONING_HISTORY"] = "all"
      expect(field("reasoning history")).to eq("drop (hosts.main)")

      env["SAMAGOTCHI_SESSION_MODEL"] = "main:spec-model"
      expect(field("reasoning history")).to eq("all (session)")
    end
  end

  describe "the profile row (offline: no server probe)" do
    before { allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("spec-model") }

    it "says a native llama.cpp host's template decides at runtime, and what the name gives otherwise" do
      write_config("hosts:\n  main:\n    host: 10.0.0.5\n    port: 8081\n")
      expect(field("profile")).to eq("from the server at runtime (default #{Samagotchi::ModelProfile::DEFAULT_NAME})")

      allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("my-gemma")
      expect(field("profile")).to eq("from the server at runtime (name says gemma4)")
    end

    it "shows a configured profile with where it came from" do
      write_config("hosts:\n  main:\n    host: 10.0.0.5\n    profile: gemma4\nmodels:\n  spec-model:\n    profile: qwen36\n")
      expect(field("profile")).to eq("qwen36 (config models: spec-model)")

      write_config("hosts:\n  main:\n    host: 10.0.0.5\n    profile: gemma4\n")
      expect(field("profile")).to eq("gemma4 (config hosts.main)")

      env["SAMAGOTCHI_MODEL_PROFILE"] = "qwen36"
      expect(field("profile")).to eq("qwen36 (env)")
    end

    it "finds models: under the alias typed after a host prefix" do
      write_config("hosts:\n  main:\n    host: 10.0.0.5\nmodel_aliases:\n  small: org/Small-1\nmodels:\n  small:\n    profile: gemma4\n")
      allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_return("main:small")
      # HostRegistry#host_for_model reads aliases from the global config, not env.
      saved = ENV["XDG_CONFIG_HOME"]
      ENV["XDG_CONFIG_HOME"] = config_home

      expect(field("profile")).to eq("gemma4 (config models: small)")
    ensure
      ENV["XDG_CONFIG_HOME"] = saved
    end

    it "names a chat host's profile as name-based" do
      write_config("hosts:\n  main:\n    host: 10.0.0.5\n    api: openai\n")
      expect(field("profile")).to eq("name-based (chat API: only strips thoughts)")
    end

    it "comes right after the loop row" do
      labels = described_class.fields(env: env).map(&:first)
      expect(labels[labels.index("loop") + 1]).to eq("profile")
    end
  end

  it "says so when no model is configured" do
    allow(Samagotchi::ModelProfile).to receive(:required_model_name).and_raise(ArgumentError)
    expect(field("model")).to eq("(not configured)")
    expect(field("host")).to eq("-")
    expect(field("model key")).to eq("-")
    expect(field("profile")).to eq("-")
  end

  it "lists installed bundles and the shipped system bundle version" do
    shipped = Samagotchi::BundleManifest.read(dir: Samagotchi::MemoryBundle::SystemBundle::GEM_BUNDLE_DIR).version
    expect(field("bundles")).to eq("(none installed; shipped system bundle #{shipped})")

    dir = File.join(bundles_dir, "samagotchi-system")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "manifest.json"), JSON.generate("name" => "samagotchi-system", "version" => "0.0.9"))
    expect(field("bundles")).to eq("samagotchi-system 0.0.9 (shipped #{shipped})")

    File.write(File.join(config_home, "samagotchi", "memories", "x.md"), "mine\n")
    File.write(File.join(dir, "manifest.json"), JSON.generate(version: "0.0.9", files: { "x.md" => { conflict: true, incoming_sha: "other" } }))
    expect(field("bundles")).to eq("samagotchi-system 0.0.9 (shipped #{shipped}) (1 file behind)")

    File.write(File.join(dir, "manifest.json"), JSON.generate(version: "0.0.9", files: { "x.md" => { conflict: true } }))
    expect(field("bundles")).to eq("samagotchi-system 0.0.9 (shipped #{shipped}) (1 file may be behind)")
  end

  it "lists every bundle with a manifest.json by name, '?' for a version it can't read" do
    { "zeta" => JSON.generate("version" => "2.0"), "broken" => "{", "list" => "[]", "nover" => "{}" }.each do |name, body|
      FileUtils.mkdir_p(File.join(bundles_dir, name))
      File.write(File.join(bundles_dir, name, "manifest.json"), body)
    end
    FileUtils.mkdir_p(File.join(bundles_dir, "empty"))
    FileUtils.mkdir_p(File.join(bundles_dir, ".hidden"))
    File.write(File.join(bundles_dir, ".hidden", "manifest.json"), "{}")
    expect(field("bundles")).to eq("broken ?, list ?, nover ?, zeta 2.0")
  end

  describe ".install_kind" do
    it "is 'installed gem' under a gem path" do
      dir = File.join(Gem.path.first, "gems", "samagotchi-9.9.9")
      expect(described_class.install_kind(dir)).to eq("installed gem")
    end

    it "is 'git checkout' for a git repo" do
      expect(described_class.install_kind(git_repo)).to eq("git checkout")
    end

    it "is 'directory' for a plain dir" do
      expect(described_class.install_kind(tmp)).to eq("directory")
    end
  end

  it "renders one aligned line per field" do
    lines = described_class.text(env: env).lines
    expect(lines.size).to eq(described_class.fields(env: env).size)
    expect(lines.first).to match(/\Aversion\s{2,}\S/)
  end

  describe "a lookup that fails" do
    before { allow(Samagotchi::Log).to receive(:warn) }

    it "keeps its fallback and is logged: the model window, the session's mutes, the shipped bundle" do
      allow(Samagotchi::ModelLookup).to receive(:for).and_raise(IOError, "config gone")
      expect(described_class.model_window(env, "m")).to be_nil

      allow(Samagotchi::Session).to receive(:valid_id?).and_raise(IOError, "state gone")
      expect(described_class.session_muted(env.merge("SAMAGOTCHI_PARENT_SESSION" => "abc"))).to eq([])

      shipped = Samagotchi::MemoryBundle::SystemBundle::GEM_BUNDLE_DIR
      allow(Samagotchi::BundleManifest).to receive(:read).and_call_original
      allow(Samagotchi::BundleManifest).to receive(:read).with(dir: shipped).and_raise(IOError, "bundle gone")
      expect(described_class.bundles_summary).to be_a(String)

      expect(Samagotchi::Log).to have_received(:warn).with(:config, "model_window_unreadable", hash_including(error: "IOError", msg: "config gone"))
      expect(Samagotchi::Log).to have_received(:warn).with(:config, "session_mutes_unreadable", hash_including(msg: "state gone"))
      expect(Samagotchi::Log).to have_received(:warn).with(:memory, "shipped_bundle_unreadable", hash_including(msg: "bundle gone"))
    end
  end
end
