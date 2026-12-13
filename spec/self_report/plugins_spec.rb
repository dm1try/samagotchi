# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "yaml"
require "digest"
require "samagotchi/self_report"
require "samagotchi/memory_bundle/installer"
require "samagotchi/plugin/runtime"
require "samagotchi/guardrails/load_failures"

# `chi self plugins [NAME]` and plain chi self's plugins row: the worker's
# answer in the agent's words, and the four cases it never guesses in.
RSpec.describe Samagotchi::SelfReport::Plugins do
  let(:tmp) { Dir.mktmpdir("self-plugins") }
  let(:id) { "0f1e2d3c-4b5a-4968-8776-655443322110" }
  let(:env) { { "SAMAGOTCHI_PARENT_SESSION" => id, "XDG_STATE_HOME" => File.join(tmp, "state") } }
  let(:client) { instance_double(Samagotchi::BridgeClient) }
  let(:hash_a) { "a1" * 32 }
  let(:hash_b) { "b2" * 32 }

  around { |example| with_config_home(File.join(tmp, "config")) { example.run } }

  after { FileUtils.rm_rf(tmp) }

  def install(name, text = "class Plugin; end\n")
    src = File.join(tmp, "src-#{name}")
    FileUtils.mkdir_p(src)
    File.write(File.join(src, "plugin.rb"), text)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(text)}" }
    File.write(File.join(src, "manifest.yml"), YAML.dump("name" => name, "version" => "1.2.0", "files" => {}, "plugin" => plugin))
    Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true).run
  end

  def sidecar(features)
    Samagotchi::WorkerSidecar.new(port: 1, bind: "127.0.0.1", session_id: id, started_at: nil, version: Samagotchi::VERSION,
                                  input_format: nil, features: features, epoch: nil, secret: nil, pid: 1, protocol: 1,
                                  audiences: {})
  end

  def live(features = [Samagotchi::WorkerLink::PLUGINS_FEATURE])
    link = Samagotchi::WorkerLink::Live.new(sidecar: sidecar(features))
    allow(Samagotchi::BridgeClient).to receive(:for_sidecar).and_return(client)
    allow(Samagotchi::WorkerLink).to receive(:resolve).and_return(link)
    link
  end

  # The worker's answer: a body, or its keys given bare (answers("v" => 1, …)).
  def answers(body = nil, status: 200, **wire)
    allow(client).to receive(:get).and_return([status, body || wire])
  end

  def row(bundle, **over)
    { "bundle" => bundle, "state" => "running", "hash" => hash_a, "origin" => { "kind" => "start", "path" => nil },
      "since" => nil, "registered" => { "hooks" => 1 }, "guard" => false, "failure" => nil, "back" => nil, "kept" => 1,
      "left" => nil, "installed" => { "version" => "1.2.0", "hash" => hash_a, "dev" => false, "path" => nil },
      "reload" => { "can" => true } }.merge(over.transform_keys(&:to_s))
  end

  describe "no answer to ask for: the plugins on disk and one line" do
    before do
      FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
      install("alpha")
      allow(Samagotchi::WorkerLink).to receive(:resolve).and_call_original
    end

    it "says it runs outside a session (no id, the no-session marker or not an id) and asks no worker" do
      [{}, { "SAMAGOTCHI_PARENT_SESSION" => "chi" }, { "SAMAGOTCHI_PARENT_SESSION" => "../x" }].each do |outside|
        text = described_class.text(env: outside)
        expect(text.lines.first).to start_with("not run inside a chi session")
        expect(text).to include("plugins installed on disk:\n- alpha 1.2.0, plugin ")
      end
      expect(Samagotchi::WorkerLink).not_to have_received(:resolve)
    end

    it "tells an older worker (no plugins feature) to restart, without asking it" do
      live(%w[activity])
      allow(client).to receive(:get)

      expect(described_class.text(env: env)).to start_with(
        "this session's worker can't say what it runs (it is older than this chi): ask the user to restart the session " \
        "(or to type /reload there for the list)\nplugins installed on disk:\n- alpha 1.2.0"
      )
      expect(client).not_to have_received(:get)
    end

    it "says a one-turn run loads the installed plugins (the session's lock held as a one-turn run's)" do
      owner = Samagotchi::OwnerLock::Owner.new(pid: 1, kind: "tui")
      allow(Samagotchi::WorkerLink).to receive(:resolve).and_return(Samagotchi::WorkerLink::None.new(owner: owner))

      expect(described_class.text(env: env)).to start_with("a one-turn run loads the installed plugins at its start\n" \
                                                           "plugins installed on disk:\n- alpha")
    end

    it "says the worker didn't answer, and why, for no worker, a starting one, a silent one and an error" do
      expect(described_class.text(env: env).lines.first).to eq(
        "this session's worker didn't answer (no worker runs it): the list below is what is on disk, not what it runs\n"
      )
      allow(Samagotchi::WorkerLink).to receive(:resolve).and_return(Samagotchi::WorkerLink::Starting.new(owner: nil))
      expect(described_class.text(env: env).lines.first).to include("(it is starting)")
      live
      answers(nil, status: nil)
      expect(described_class.text(env: env).lines.first).to include("(no reply in 2 s)")
      answers({ "error" => "bridge_error" }, status: 500)
      expect(described_class.text(env: env).lines.first).to include("(HTTP 500)")
      expect(described_class.text("alpha", env: env)).to end_with("plugins installed on disk:\n- #{described_class.disk_line(Samagotchi::InstalledBundles.standing("alpha"))}")
    end
  end

  describe "a worker that answers" do
    before { live }

    it "words each row: a trial with its failed mark and way back, a plugin a restart must change, one not loaded" do
      trial = row("knowledge", hash: hash_b, origin: { "kind" => "folder", "path" => "/w/knowledge" }, back: hash_a, kept: 2,
                               failure: { "kind" => "hook", "hook" => "plugin.rb (bundle knowledge) before_tool_call hook",
                                          "error" => "RuntimeError: boom" })
      answers("v" => 1, "plugins" => [
        trial,
        row("mcp", reload: { "can" => false, "why" => "out_of_scope", "detail" => %w[services tool_sources] }),
        row("cost-cap", guard: true, reload: { "can" => false, "why" => "guard", "detail" => nil }),
        row("later", state: "not_loaded", hash: nil, origin: nil,
                     reload: { "can" => false, "why" => "not_at_start", "detail" => nil }),
        row("broken", state: "failed_to_load", hash: nil, origin: nil,
                      failure: { "kind" => "load", "reason" => "SyntaxError: x", "location" => "plugin.rb:3" }),
        row("gone", installed: nil, reload: { "can" => false, "why" => "removed", "detail" => nil }),
        row("bare", installed: nil, reload: { "can" => false, "why" => "no_plugin", "detail" => nil })
      ])

      expect(described_class.text(env: env)).to eq(<<~TEXT.chomp)
        plugins in this session's worker:
        - knowledge@b2b2b2b2, a trial from /w/knowledge; on disk a1a1a1a1; marked failed (plugin.rb (bundle knowledge) before_tool_call hook: RuntimeError: boom)
          can reload: yes (the user types /reload knowledge; the agent asks with plugin_reload; --back loads a1a1a1a1)
        - mcp@a1a1a1a1, the version this worker started on
          can reload: no, a change needs a session restart (services, tool sources)
        - cost-cap@a1a1a1a1, the version this worker started on
          can reload: no, a change needs a session restart (a guard)
        - later: not loaded in this worker (installed after it started)
          can reload: no, it was installed after this worker started: a session restart loads it
        - broken: failed to load in this worker (SyntaxError: x at plugin.rb:3)
          can reload: yes (the user types /reload broken; the agent asks with plugin_reload)
        - gone@a1a1a1a1, the version this worker started on; not installed with a plugin now
          can reload: no, it was uninstalled after this worker started: a session restart drops it
        - bare@a1a1a1a1, the version this worker started on; not installed with a plugin now
          can reload: no, its installed bundle has no plugin: a session restart drops it
      TEXT
    end

    it "words a test bundle (a folder's, not installed) and its kept versions as one" do
      folder = { "kind" => "folder", "path" => "/w/probe" }
      answers("v" => 1, "plugins" => [row("probe", origin: folder, installed: nil, back: hash_b)],
              "versions" => [{ "hash" => hash_a, "state" => "running", "failure" => nil, "refused" => nil, "asked" => false,
                               "dropped" => false, "origin" => folder, "ran_at" => nil }])

      expect(described_class.text("probe", env: env)).to eq(<<~TEXT.chomp)
        plugins in this session's worker:
        - probe@a1a1a1a1, a test bundle from /w/probe; not installed
          can reload: yes (the user types /reload probe; the agent asks with plugin_reload; --back loads b2b2b2b2)
        probe: 1 version kept in this worker, the newest run first:
        - a1a1a1a1 running, a test bundle from /w/probe
      TEXT
    end

    it "words a plugin's no_reload reason on its self-report line" do
      answers("v" => 1, "plugins" => [
        row("probe", reload: { "can" => false, "why" => "no_reload", "detail" => "keep the connection" })
      ])

      expect(described_class.text(env: env)).to include(
        "- probe@a1a1a1a1, the version this worker started on\n  " \
        "can reload: no, the plugin says it can't be reloaded on the fly (keep the connection)"
      )
    end

    it "says the agent's approved switch that waits for the turn's end (plan D)" do
      answers("v" => 1, "plugins" => [row("probe", waiting: { "form" => "from", "hash" => "9f3e21aa#{"0" * 56}", "asked_by" => "agent" }),
                                      row("old", waiting: { "form" => "out", "hash" => nil, "asked_by" => "agent" })])

      lines = described_class.text(env: env).lines.map(&:chomp)
      expect(lines).to include("  probe: 9f3e21aa waits for the turn's end (the agent asked; the user approved)",
                               "  old: going out waits for the turn's end (the agent asked; the user approved)")
    end

    it "words a test bundle the agent's approved switch waits to load: not loaded yet, never unknown ()" do
      # The row Runtime#state gives for it (no record, no standing).
      answers("v" => 1, "plugins" => [row("probe", state: "not_loaded", hash: nil, origin: nil, registered: {}, installed: nil,
                                                   reload: { "can" => false, "why" => "unknown", "detail" => nil },
                                                   waiting: { "form" => "from", "hash" => "9f3e21aa#{"0" * 56}", "asked_by" => "agent" })])

      expect(described_class.text(env: env)).to eq(<<~TEXT.chomp)
        plugins in this session's worker:
        - probe: not loaded yet (a test bundle, not installed)
          can reload: no, nothing of it runs here: a folder loads with the user's /reload probe --from PATH or the agent's plugin_reload(bundle: "probe", from: "PATH")
          probe: 9f3e21aa waits for the turn's end (the agent asked; the user approved)
      TEXT
    end

    it "keeps installed-after words for a waiting name whose bundle is on disk without a plugin" do
      answers("v" => 1, "plugins" => [row("bare", state: "not_loaded", hash: nil, origin: nil, installed: nil,
                                                  reload: { "can" => false, "why" => "no_plugin", "detail" => nil })])
      expect(described_class.text(env: env)).not_to include("a test bundle")
    end

    it "drops an empty () after a reason this chi has no words for" do
      answers("v" => 1, "plugins" => [row("newer", reload: { "can" => false, "why" => "some_new_kind", "detail" => nil })])
      expect(described_class.text(env: env)).to include("can reload: no, some_new_kind\n").or end_with("can reload: no, some_new_kind")
    end

    it "asks one bundle with its kept versions, and says a bundle it doesn't know" do
      answers("v" => 1, "plugins" => [row("alpha"), row("beta")],
              "versions" => [{ "hash" => hash_a, "state" => "running", "failure" => nil, "refused" => nil, "asked" => false,
                               "dropped" => false, "origin" => { "kind" => "start", "path" => nil }, "ran_at" => nil },
                             { "hash" => hash_b, "state" => "read", "failure" => nil, "refused" => "manifest.yml does not read",
                               "asked" => false, "dropped" => false, "origin" => { "kind" => "folder", "path" => "/w" },
                               "ran_at" => nil }])

      expect(described_class.text("alpha", env: env)).to eq(<<~TEXT.chomp)
        plugins in this session's worker:
        - alpha@a1a1a1a1, the version this worker started on
          can reload: yes (the user types /reload alpha; the agent asks with plugin_reload)
        alpha: 2 versions kept in this worker, the newest run first:
        - a1a1a1a1 running, the version this worker started on
        - b2b2b2b2 refused (manifest.yml does not read), a trial from /w
      TEXT
      expect(client).to have_received(:get).with("plugins?bundle=alpha")
      # A worker that takes longer is said not to answer (never the client's 30 s).
      expect(Samagotchi::BridgeClient).to have_received(:for_sidecar).with(id, anything, hash_including(read_timeout: 2)).at_least(:once)
      # The worker's ?bundle=nope answer: nope's kept versions, none.
      answers("v" => 1, "plugins" => [row("alpha"), row("beta")], "versions" => [])
      expect(described_class.text("nope", env: env)).to eq("no plugin named nope runs in this session's worker or is installed")
    end

    describe "what a plugin registered, by name (plan C3)" do
      let(:names) do
        { "commands" => ["/knowledge"], "tools" => %w[knowledge_search knowledge_read knowledge_add knowledge_list],
          "hooks" => %w[before_turn after_turn] }
      end

      it "names them for chi self plugins NAME only, the list of all plugins staying two lines a plugin" do
        answers("v" => 1, "plugins" => [row("knowledge", names: names), row("beta")], "versions" => [])

        expect(described_class.text("knowledge", env: env).lines.map(&:chomp).first(6)).to eq(
          ["plugins in this session's worker:",
           "- knowledge@a1a1a1a1, the version this worker started on",
           "  can reload: yes (the user types /reload knowledge; the agent asks with plugin_reload)",
           "  commands: /knowledge",
           "  tools: knowledge_search, knowledge_read, knowledge_add, knowledge_list",
           "  hooks: before_turn, after_turn"]
        )
        expect(described_class.text(env: env)).not_to include("tools:")
      end

      it "shows the first 40 of a kind and how many more the list has" do
        tools = (1..52).map { |n| "t#{n}" }
        answers("v" => 1, "plugins" => [row("many", names: { "tools" => tools })], "versions" => [])

        line = described_class.text("many", env: env).lines.map(&:chomp).find { |text| text.start_with?("  tools:") }
        expect(line).to eq("  tools: #{tools.first(40).join(", ")}, …and 12 more")
      end

      it "uses the registered count for a kind whose capped name list was shorter" do
        tools = (1..200).map { |n| "tool#{n}" }
        answers("v" => 1, "plugins" => [row("many", names: { "tools" => tools },
                                                    registered: { "tools" => 500 })], "versions" => [])

        line = described_class.text("many", env: env).lines.map(&:chomp).find { |text| text.start_with?("  tools:") }
        expect(line).to eq("  tools: #{tools.first(40).join(", ")}, …and 460 more")
      end

      it "says registered at load for a plugin with init tasks, and keeps each name on one line" do
        answers("v" => 1, "plugins" => [row("mcp", names: { "services" => ["mcp:pool"], "inits" => ["starting\nservers"],
                                                            "tool_sources" => ["mcp\u202Eservers"] })],
                "versions" => [])

        expect(described_class.text("mcp", env: env).lines.map(&:chomp)[3, 4]).to eq(
          ["  registered at load:", "    services: mcp:pool", "    init tasks: starting\\nservers", "    tool sources: mcp\\u202Eservers"]
        )
      end

      it "words a kind this chi has no words for as its key, \"_\" as a space" do
        answers("v" => 1, "plugins" => [row("newer", names: { "foo_bars" => ["x"], "init_tasks" => ["y"] })], "versions" => [])

        lines = described_class.text("newer", env: env).lines.map(&:chomp)
        expect(lines).to include("  foo bars: x", "  init tasks: y")
      end

      it "has no name lines for an older worker's row (no names key) or a row with none" do
        answers("v" => 1, "plugins" => [row("alpha"), row("beta", names: nil)], "versions" => [])

        expect(described_class.text("alpha", env: env).lines.size).to eq(4)
        expect(described_class.text("beta", env: env).lines.size).to eq(4)
      end

      it "reads the names the runtime's state puts on the wire" do
        runtime = Samagotchi::Plugin::Runtime.new(failures: Samagotchi::Guardrails::LoadFailures.new)
        src = Samagotchi::Plugin::Source.of_texts([["plugin.rb", "/x/plugin.rb", "class Plugin; end\n"]])
        runtime.loaded(Samagotchi::Plugin::LoadRecord.new(bundle: "solo", code_hash: src.code_hash, namespace: Module.new,
                                                          counts: { tools: 1 }, guard: false, source: src,
                                                          origin: Samagotchi::Plugin::Origin.new(kind: :start),
                                                          names: { tools: ["solo_find"] }))
        answers(JSON.parse(JSON.generate(v: 1, plugins: runtime.state.map(&:to_wire), versions: [])))

        expect(described_class.text("solo", env: env)).to include("\n  tools: solo_find")
      end
    end

    it "says the kept versions of a test bundle taken out, which has no row" do
      folder = { "kind" => "folder", "path" => "/w/probe" }
      answers("v" => 1, "plugins" => [],
              "versions" => [{ "hash" => hash_a, "state" => "loaded", "failure" => nil, "refused" => nil, "asked" => false,
                               "dropped" => false, "origin" => folder, "ran_at" => nil }])

      expect(described_class.text("probe", env: env)).to eq(<<~TEXT.chomp)
        no plugin named probe runs in this session's worker or is installed
        probe: 1 version kept in this worker, the newest run first:
        - a1a1a1a1 loaded, a test bundle from /w/probe
      TEXT
    end

    it "words an installed-since row that can reload with the start-only limit (plan J2)" do
      answers("v" => 1, "plugins" => [row("later", state: "not_loaded", hash: nil, origin: nil, reload: { "can" => true })])
      expect(described_class.text(env: env)).to eq(<<~TEXT.chomp)
        plugins in this session's worker:
        - later: not loaded in this worker (installed after it started)
          can reload: yes (the user types /reload later; the agent asks with plugin_reload; a plugin with audiences or judgments still needs a restart)
      TEXT
    end

    it "START_ONLY no longer names init tasks in chi self plugins' row" do
      answers("v" => 1, "plugins" => [row("later", state: "not_loaded", hash: nil, origin: nil, reload: { "can" => true })])

      expect(described_class.text(env: env)).to include("a plugin with audiences or judgments still needs a restart")
      expect(described_class.text(env: env)).not_to include("init tasks, a tool source")
    end

    it "START_ONLY names only audiences and judgments in chi bundle install's Plugin line and in chi self plugins' row" do
      answers("v" => 1, "plugins" => [row("later", state: "not_loaded", hash: nil, origin: nil, reload: { "can" => true })])

      expect(described_class.text(env: env)).to include("a plugin with audiences or judgments still needs a restart")
      expect(described_class.text(env: env)).not_to include("tool source")
    end

    it "reads the rows the runtime's state puts on the wire" do
      runtime = Samagotchi::Plugin::Runtime.new(failures: Samagotchi::Guardrails::LoadFailures.new)
      src = Samagotchi::Plugin::Source.of_texts([["plugin.rb", "/x/plugin.rb", "class Plugin; end\n"]])
      runtime.loaded(Samagotchi::Plugin::LoadRecord.new(bundle: "solo", code_hash: src.code_hash, namespace: Module.new,
                                                        counts: { hooks: 1 }, guard: false, source: src,
                                                        origin: Samagotchi::Plugin::Origin.new(kind: :start)))
      answers(JSON.parse(JSON.generate(v: 1, plugins: runtime.state.map(&:to_wire))))

      expect(described_class.text(env: env)).to eq(
        "plugins in this session's worker:\n- solo@#{src.code_hash[0, 8]}, the version this worker started on; not installed with a plugin now\n  " \
        "can reload: no, it was uninstalled after this worker started: the user's /reload solo --out takes it out, or the agent asks with plugin_reload(out: true) " \
        "(a session restart drops it too)"
      )
    end

    it "gives plain chi self one row only when a plugin runs another version than on disk or failed" do
      answers("v" => 1, "plugins" => [row("alpha"), row("beta")])
      expect(described_class.summary(env: env)).to be_nil
      expect(Samagotchi::SelfReport.plugins_row(env)).to eq([])

      answers("v" => 1, "plugins" => [
        row("alpha", hash: hash_b, origin: { "kind" => "folder", "path" => "/w" },
                     failure: { "kind" => "hook", "hook" => "h", "error" => "e" }),
        row("beta", hash: hash_b), row("gamma"),
        row("delta", state: "failed_to_load", hash: nil, failure: { "kind" => "load", "reason" => "x", "location" => nil })
      ])
      summary = "3 loaded in this worker, 1 trial, 1 not the version on disk, 1 marked failed, 1 failed to load " \
                "(chi self plugins lists them)"
      expect(described_class.summary(env: env)).to eq(summary)
      expect(Samagotchi::SelfReport.plugins_row(env)).to eq([["plugins", summary]])
    end
  end

  it "leaves plain chi self's row out, with one log line, for an answer it can't read" do
    live
    answers("v" => 1, "plugins" => ["not a row", 3])
    allow(Samagotchi::Log).to receive(:warn)

    expect(Samagotchi::SelfReport.plugins_row(env)).to eq([])
    expect(Samagotchi::Log).to have_received(:warn).with(:plugins, "self_plugins_row_failed", hash_including(:error))
  end

  it "leaves plain chi self's row out with no worker to ask" do
    expect(described_class.summary(env: {})).to be_nil
    expect(described_class.summary(env: env)).to be_nil
  end
end
