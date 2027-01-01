# frozen_string_literal: true

require "samagotchi/turn_context"
require "spec_helper"
require "socket"
require "tmpdir"
require "fileutils"
require "yaml"
require "samagotchi/testing"
require "samagotchi/web/roles"

# Samagotchi::Testing::Bundle: a bundle loaded through chi's own loaders,
# fired and called through its registries, with the edges recorded.
RSpec.describe Samagotchi::Testing::Bundle do
  let(:dir) { Dir.mktmpdir("kit-bundle-") }
  let(:loaded) { [] }
  let(:plugin) do
    <<~RUBY
      class Plugin
        VERSION_SEEN = Samagotchi::VERSION

        def initialize(settings) = @word = settings.fetch("word", "hi")

        def register(chi)
          chi.command("/say", "says the word") { |args, ctx| ctx.notify("\#{@word} \#{args}"); "said" }
          chi.tool("shout", "shouts", params: { text: { type: "string", required: true }, times: { type: "integer" } }) do |args, _ctx|
            ([args["text"].upcase] * (args["times"] || 1)).join(" ")
          end
          chi.on(:after_turn) { |event, ctx| ctx.card(title: "done", body: event[:status].to_s) }
          chi.on(:before_turn) { |event, ctx| event[:steered] = ctx.steer("go on") }
          chi.on(:generation_progress) do |event, ctx|
            raise "broken stream hook" if event[:text] == "boom"

            ctx.stop_generation("cut") if event[:text] == "cut"
            ctx.stop_turn("stop") if event[:text] == "stop"
          end
          chi.init("warming up") { |ctx| "ready in \#{ctx.cwd}" }
        end
      end
    RUBY
  end

  after do
    loaded.each(&:shutdown)
    FileUtils.rm_rf(dir)
  end

  # A bundle in +dir+: plugin.rb, when given.
  def write_bundle(plugin: nil, name: "kit-test", manifest: {})
    manifest = { "name" => name, "version" => "1.0.0", "files" => {}, **manifest }
    if plugin
      File.write(File.join(dir, "plugin.rb"), plugin)
      manifest["plugin"] = { "file" => "plugin.rb", "sha256" => "" }
    end
    File.write(File.join(dir, "manifest.yml"), YAML.dump(manifest))
    dir
  end

  # A plugin whose #register is +lines+ (Ruby, chi in scope).
  def plugin_with(*lines)
    "class Plugin\n  def register(chi)\n#{lines.join("\n")}\n  end\nend\n"
  end

  def load(**) = described_class.load(dir, **).tap { |bundle| loaded << bundle }

  # A manifest's panels: as chi web serves them to a role (Panels.visible
  # over Web::Roles.holds?), no plugin needed.
  describe "#panels(seen_by:)" do
    before do
      File.write(File.join(dir, "manifest.yml"), YAML.dump(
        "name" => "kit-test", "version" => "1.0.0", "files" => {},
        "panels" => [{ "name" => "share", "slot" => "session_bar", "label" => "participants", "view" => "/participants" },
                     { "name" => "rules", "slot" => "participant_bar", "visible_to" => "kit-test.view",
                       "blocks" => [{ "text" => "chi acts under the owner's rules" }] }]
      ))
    end

    it "gives the owner every panel, a participant those visible_to lets them see" do
      bundle = load
      expect(bundle.panels(seen_by: :owner).map(&:name)).to eq(%w[share rules])
      expect(bundle.panels(seen_by: :participant)).to eq([])
      stub_const("Samagotchi::Web::Roles::BUNDLE", { participant: %w[kit-test.view] }.freeze)
      expect(bundle.panels(seen_by: :participant).map(&:to_h))
        .to eq([{ "name" => "rules", "slot" => "participant_bar", "visible_to" => "kit-test.view",
                  "blocks" => [{ "text" => "chi acts under the owner's rules" }] }])
    end
  end

  # A button's command as chi web sends it: the turn's id, a newline, the text.
  it "gives the manifest's buttons, and the conversation up to a turn to the command" do
    write_bundle(plugin: <<~RUBY, manifest: { "message_actions" => [{ "name" => "n", "on" => "answer", "label" => "Note", "command" => "/note about {turn}" }] })
      class Plugin
        def register(chi)
          chi.command("/note", "d", anytime: true) do |args, ctx|
            turn, text = args.delete_prefix("about ").split("\\n", 2)
            "\#{text}: \#{ctx.messages(through: turn).last[:content]}"
          end
        end
      end
    RUBY
    bundle = load
    bundle.set(messages: [{ role: "user", content: "q", turn_id: "t1" }, { role: "model", content: "first" },
                          { role: "user", content: "q2", turn_id: "t2" }, { role: "model", content: "second" }])

    action = bundle.message_actions.first
    expect(bundle.command("#{action.command.sub("{turn}", "t1")}\nkeep it")).to eq("keep it: first")
  end

  it "loads the plugin through chi's loader, with chi's built-ins registered beside it" do
    write_bundle(plugin: plugin)
    bundle = load(settings: { word: "hey" })

    expect(bundle.name).to eq("kit-test")
    expect(bundle.api.counts).to include(commands: 1, tools: 1, hooks: 3, inits: 1)
    expect(bundle.bundle_commands.map(&:name)).to eq(["/say"])
    expect(bundle.bundle_tools.map(&:name)).to eq(["shout"])
    expect(bundle.commands.lookup("/model").source).to eq("core")
    expect(bundle.tools["execute"]).not_to be_nil
    expect(bundle.hook_names(:after_turn)).to eq([["kit-test", "plugin.rb", 100]])
    expect(bundle.namespace::Plugin::VERSION_SEEN).to eq(Samagotchi::VERSION)
    expect(bundle.ctx).to be_a(Samagotchi::Plugin::Context)
    expect(bundle.ctx.settings).to eq("word" => "hey")
  end

  it "gives ctx.projects from bundle.set(projects:), with [] by default" do
    write_bundle(plugin: plugin_with('chi.command("/projects", "projects") { |_args, ctx| ctx.projects }'))
    bundle = load
    expect(bundle.command("/projects")).to eq([])

    rows = [{ name: "alpha", root: "/tmp/alpha", sessions: 1, waiting: 0,
              updated_at: "2027-01-01T12:00:00Z", card: nil, memories_dir: "/tmp/memories" }]
    bundle.set(projects: rows)
    result = bundle.command("/projects")

    expect(result).to eq(rows)
    expect(result).to be_frozen
    expect(result.first).to be_frozen
    expect(result.first.keys).to eq(%i[name root sessions waiting updated_at card memories_dir])
  end

  it "gives no ctx.projects without a session id, even when rows were set" do
    write_bundle(plugin: plugin_with('chi.command("/projects", "projects") { |_args, ctx| ctx.projects }'))
    bundle = load
    bundle.set(session_id: nil, projects: [{ name: "alpha", root: "/tmp/alpha", sessions: 1, waiting: 0,
                                             updated_at: "2027-01-01T12:00:00Z", card: nil, memories_dir: "/tmp/memories" }])

    expect(bundle.command("/projects")).to eq([])
  end

  describe "session_settings (a session's --set values)" do
    let(:settings_plugin) do
      <<~RUBY
        class Plugin
          def initialize(settings) = @at_load = settings

          def register(chi)
            chi.command("/seen", "what it sees") { |_args, ctx| [@at_load, ctx.settings] }
          end
        end
      RUBY
    end

    def write_settings_bundle(session_settings: %w[cap])
      write_bundle(plugin: settings_plugin)
      path = File.join(dir, "manifest.yml")
      File.write(path, YAML.dump(YAML.load_file(path).merge("session_settings" => session_settings)))
    end

    it "lays them over the config in ctx.settings; the plugin's initialize sees the config only" do
      write_settings_bundle
      bundle = load(settings: { cap: 5, warn_at: 0.5 }, session_settings: { cap: 0.25 })

      at_load, seen = bundle.command("/seen")
      expect(at_load).to eq("cap" => 5, "warn_at" => 0.5)
      expect(seen).to eq("cap" => 0.25, "warn_at" => 0.5)
      expect(seen).to be_frozen
      expect(bundle.recorder[:setup].settings.bundles).to eq("kit-test" => { "cap" => 0.25 })
    end

    it "changes them mid-test with set(session_settings:), on a new session id so the per-session cache is rebuilt" do
      write_settings_bundle
      bundle = load(settings: { cap: 5 })
      expect(bundle.command("/seen").last).to eq("cap" => 5)

      bundle.set(session_settings: { cap: 1 })
      expect(bundle.command("/seen").last).to eq("cap" => 1)
      expect(bundle.ctx.session_id).to eq("test-session-2")

      bundle.set(session_settings: { cap: 2 }, session_id: "other")
      expect(bundle.command("/seen").last).to eq("cap" => 2)
      expect(bundle.ctx.session_id).to eq("other")
    end

    it "gives the config only before the session is bound (no session id yet)" do
      write_settings_bundle
      bundle = load(settings: { cap: 5 }, session_settings: { cap: 1 }, host: { session_id: nil })
      expect(bundle.command("/seen").last).to eq("cap" => 5)

      bundle.set(session_id: "bound")
      expect(bundle.command("/seen").last).to eq("cap" => 1)
    end

    it "refuses a key the manifest doesn't list in session_settings:, as chi --set does" do
      write_settings_bundle(session_settings: %w[cap])
      expect { load(session_settings: { default: 1 }) }.to raise_error(ArgumentError, "session_settings kit-test.default: kit-test takes cap")
      write_settings_bundle(session_settings: [])
      expect { load(session_settings: { cap: 1 }) }.to raise_error(ArgumentError, /kit-test takes no session settings/)
    end
  end

  it "fires :question_asked as chi's seams do: the step's text and fields in, the checked refs out" do
    write_bundle(plugin: plugin_with(<<~RUBY))
      chi.on(:question_asked) do |event|
        q = event[:question]
        event[:notify].call([event[:kind], event[:text], q[:question], q.frozen?, event[:ask_user].call(question: "no").inspect].join("|"))
        event[:refs].call(match: "T-1", kind: "issue", target: { id: "T-1" },
                          actions: [{ id: "open", label: "Open", url: "https://example.test/T-1" }])
      end
    RUBY
    bundle = load

    refs = bundle.question_asked("Proceed with T-1?", kind: "approval", question: { question: "Go?" })
    expect(refs).to eq([{ match: "T-1", kind: "issue", target: { id: "T-1" },
                          actions: [{ id: "open", label: "Open", url: "https://example.test/T-1" }] }])
    expect(bundle.notices.map(&:text)).to eq(["approval|Proceed with T-1?|Go?|true|nil"])
    expect(bundle.questions).to be_empty
  end

  it "question_asked: no refs from the hooks is an empty list; a raising hook fails the call" do
    write_bundle(plugin: plugin_with("chi.on(:question_asked) { raise 'boom' }"))
    bundle = load

    expect { bundle.question_asked("x") }.to raise_error(Samagotchi::Testing::HookFailed, /boom/)
    expect(bundle.lenient { bundle.question_asked("x") }).to eq([])
  end

  it "fires :after_turn as a finished turn does: the answer in, the display and the checked refs out" do
    write_bundle(plugin: plugin_with(<<~RUBY))
      chi.on(:after_turn) do |event|
        event[:present].call { |text| text.sub("A-1", "**A-1**") } if event[:answer].to_s.include?("A-1")
        event[:refs].call(match: "A-1", kind: "issue", target: { id: "A-1" })
        event[:refs].call(match: "a.rb", kind: "file", target: { path: "a.rb" })
        event[:refs].call(match: "B-1", kind: "Not A Kind", target: { id: "B-1" })
      end
    RUBY
    bundle = load(host: { cwd: dir })
    File.write(File.join(dir, "a.rb"), "")

    answer = nil
    expect { answer = bundle.after_turn([{ role: "user", content: "q" }, { role: "model", content: "see A-1" }]) }
      .to output(/kind is a short lowercase word/).to_stderr
    expect(answer.shown).to eq("see **A-1**")
    expect(answer.refs).to eq([{ match: "A-1", kind: "issue", target: { id: "A-1" }, actions: [] },
                               { match: "a.rb", kind: "file", target: { path: File.join(File.realpath(dir), "a.rb") }, actions: [] }])
    # A turn with no answer has nothing to show it on.
    expect(bundle.after_turn([{ role: "user", content: "q" }], status: "canceled").to_h).to eq(shown: nil, refs: [])
  end

  it "runs the bundle's own guardrails/*.yml rules on a tool call, in the config's mode, and refuses a bad file" do
    write_bundle
    FileUtils.mkdir_p(File.join(dir, "guardrails"))
    rules = File.join(dir, "guardrails", "rules.yml")
    File.write(rules, <<~YAML)
      rules:
        - { id: no-push, tool: shell, command: 'git push', verdict: deny, reason: no pushing }
        - { id: strict-only, tool: shell, command: 'git pull', modes: strict, verdict: ask }
    YAML
    push, pull = ["git push", "git pull"].map { |command| { name: "execute", content: command } }
    Samagotchi::Testing::Sandbox.with do |sandbox|
      bundle = load
      verdict = bundle.tool_call(push)
      expect([verdict.decision, verdict.rule, verdict.source, verdict.reason]).to eq([:deny, "no-push", "bundle kit-test", "no pushing"])
      expect(bundle.tool_call(pull)).to be_allow
      sandbox.config("guardrails" => { "mode" => "strict" })
      expect(bundle.tool_call(pull)).to be_ask
      File.write(rules, "rules: [{ id: x, colour: red }]")
      expect { bundle.tool_call(pull) }.to raise_error(Samagotchi::Guardrails::Rules::ParseError, /colour/)
    end
  end

  it "says what a toolkit declares and leaves out of chi's and the bundle's tools" do
    write_bundle(plugin: plugin_with(<<~RUBY))
      chi.toolkit "small", base: "lean", add: %w[delegate shout missing], remove: %w[edit]
      chi.tool("shout", "shouts", declare: :kit) { "HI" }
    RUBY
    bundle = load

    kit = bundle.toolkit_tools("small")
    expect(kit.declared).to include("read", "delegate", "shout")
    expect(kit.declared + kit.left_out).not_to include("missing")
    expect(kit.left_out).to include("edit", "ask_session")
    expect(bundle.toolkit_tools("lean").declared).not_to include("shout")
    expect(bundle.toolkit_tools("lean", add: ["shout"]).declared).to include("shout")
    expect { bundle.toolkit_tools("nope") }.to raise_error(ArgumentError, /nope/)
  end

  it "reads the chi-ui blocks of the prompt sections, or of a text, as chi web does" do
    write_bundle(plugin: plugin_with(<<~'RUBY'))
      chi.prompt_section("teach") { "Use:\n```chi-ui\ntype: picks\nrows:\n  - { id: a, text: t, options: [x, y] }\n```\ndone" }
    RUBY
    bundle = load

    expect(bundle.widgets.map { |widget| [widget.type, widget.ok?, widget.lenient?] }).to eq([["picks", true, false]])
    expect(bundle.widgets("```chi-ui\ntype: nope\n```\n").map(&:error)).to eq(['unknown type "nope" (picks or walk)'])
    expect(bundle.widgets("no block")).to eq([])
  end

  it "reads the session's attached sources as ctx.context stored them" do
    write_bundle(plugin: plugin_with(""))
    Samagotchi::Testing::Sandbox.with do |sandbox|
      bundle = load(host: { session_id: sandbox.save_session, cwd: sandbox.work_dir })
      bundle.ctx.context.attach(name: "ci", cmd: "echo ok", why: "the build")
      expect(bundle.context_sources).to match([have_attributes(name: "ci", cmd: "echo ok", why: "the build", added_by: "plugin:kit-test")])
    end
  end

  it "announces a peer's session here, of this project or another, as ctx.peers reads it" do
    write_bundle(plugin: plugin_with(""))
    Samagotchi::Testing::Sandbox.with do |sandbox|
      bundle = load(host: { session_id: sandbox.save_session, cwd: sandbox.work_dir })
      # Short: a socket's path has a ~104-byte limit.
      sockets = Dir.mktmpdir("kit", "/tmp")
      addresses = %w[a b].map { |name| File.join(sockets, name).tap { |path| UNIXServer.new(path).close } }
      near = bundle.announce_peer("echo", session: "echo0001-0000-4000-8000-000000000001", address: addresses.first)
      far = bundle.announce_peer("echo", session: "echo0002-0000-4000-8000-000000000002", address: addresses.last,
                                          cwd: sandbox.bin_dir, at: Time.now - 60)
      expect(bundle.ctx.peers.here("echo")).to eq([near])
      expect(bundle.ctx.peers.elsewhere("echo")).to eq([far])
    ensure
      FileUtils.rm_rf(sockets) if sockets
    end
  end

  it "fails to load a plugin whose command clashes with chi's own, as chi would" do
    write_bundle(plugin: "class Plugin; def register(chi) = chi.command('/model', 'x') { nil }; end")
    expect { load }.to raise_error(ArgumentError, "command /model is already registered (core)")
  end

  it "leaves the sandbox it entered when building the registries fails" do
    write_bundle
    before = ENV.to_h
    allow(Samagotchi::Plugin::Registries).to receive(:new).and_raise(RuntimeError, "no registries")

    expect { load }.to raise_error(RuntimeError, "no registries")

    expect(Samagotchi::Testing::Sandbox.current).to be_nil
    # The keys only: a failure must not print the environment's values.
    expect(ENV.keys.select { |key| ENV[key] != before[key] } | (before.keys - ENV.keys)).to eq([])
  end

  it "runs a command with the text after its name, and records what the ctx helpers did" do
    write_bundle(plugin: plugin)
    bundle = load
    expect(bundle.command("/say  there ")).to eq("said")
    expect(bundle.notices.map(&:to_h)).to eq([{ text: "hi there", level: :info, hook: "plugin.rb (bundle kit-test)", fallback_for: nil }])
    expect { bundle.command("/model") }.to raise_error(ArgumentError, /chi's own command/)
  end

  it "calls a tool with its args typed by the schema, returning the text the model reads" do
    write_bundle(plugin: plugin)
    expect(load.tool("shout", text: "a", times: "2")).to eq("A A")
  end

  it "fires an event with its type and the runtime helpers, through the plugin's real Context" do
    write_bundle(plugin: plugin)
    bundle = load
    event = bundle.fire(:before_turn, prompt: "x")
    expect(event).to include(type: :before_turn, prompt: "x", steered: true)
    expect(bundle.steers.map(&:to_h)).to eq([{ text: "go on", hook: "plugin.rb (bundle kit-test)" }])

    bundle.set(running: false)
    expect(bundle.fire(:before_turn)[:steered]).to be false

    bundle.fire(:after_turn, status: "completed")
    card = bundle.cards.last
    expect(card).to include(type: :card, source: "kit-test", title: "done", body: "completed", level: :info, actions: [])
    expect(card[:id]).to match(/\A\h{8}\z/)
  end

  describe "bundle.set(cost:), what ctx.cost reads" do
    let(:spend) do
      <<~RUBY
        class Plugin
          def initialize(_settings); end

          def register(chi)
            chi.command("/spend", "shows ctx.cost") do |_args, ctx|
              cost = ctx.cost
              [cost.total, cost.reported, cost.estimated, cost.side, cost.known?]
            end
          end
        end
      RUBY
    end

    before { write_bundle(plugin: spend) }

    it "is zero and known when the test sets none" do
      expect(load.command("/spend")).to eq([0.0, 0.0, 0.0, 0.0, true])
    end

    it "takes a number (reported USD) or a hash of the parts" do
      bundle = load
      expect(bundle.set(cost: 2.5).command("/spend")).to eq([2.5, 2.5, 0.0, 0.0, true])

      bundle.set(cost: { reported: 2.0, estimated: 0.5, side: 0.1, known: true })
      expect(bundle.command("/spend")).to eq([2.5, 2.0, 0.5, 0.1, true])
      expect(bundle.set(cost: { known: false }).command("/spend")).to eq([0.0, 0.0, 0.0, 0.0, false])
    end

    it "takes a callable, called at each read" do
      reads = 0
      bundle = load(host: { cost: -> { reads += 1 } })
      expect(bundle.command("/spend").first).to eq(1.0)
      expect(bundle.command("/spend").first).to eq(2.0)
      expect(reads).to eq(2)
    end

    it "refuses an unknown part" do
      bundle = load(host: { cost: { spent: 1 } })
      expect { bundle.command("/spend") }.to raise_error(ArgumentError, /spent/)
    end
  end

  describe "bundle.set(usage:), what ctx.usage reads" do
    let(:work) do
      <<~RUBY
        class Plugin
          def initialize(_settings); end

          def register(chi)
            chi.command("/work", "shows ctx.usage") do |_args, ctx|
              usage = ctx.usage
              [usage.turns, usage.tool_calls, usage.tool_calls_by_tool, usage.steps, usage.active_ms, usage.tool_ms_by_tool]
            end
          end
        end
      RUBY
    end

    before { write_bundle(plugin: work) }

    it "is zero when the test sets none" do
      expect(load.command("/work")).to eq([0, 0, {}, 0, 0, {}])
    end

    it "takes a hash of the parts, the totals defaulting to the sums by tool" do
      bundle = load
      bundle.set(usage: { turns: 2, tool_calls_by_tool: { read: 3, task_wait: 1 }, tool_ms_by_tool: { "read" => 900 } })
      expect(bundle.command("/work")).to eq([2, 4, { "read" => 3, "task_wait" => 1 }, 0, 900, { "read" => 900 }])
      bundle.set(usage: { tool_calls: 7, active_ms: 60_000, steps: 5 })
      expect(bundle.command("/work")).to eq([0, 7, {}, 5, 60_000, {}])
    end

    it "takes a callable, called at each read" do
      reads = 0
      bundle = load(host: { usage: -> { { tool_calls: reads += 1 } } })
      expect(bundle.command("/work")[1]).to eq(1)
      expect(bundle.command("/work")[1]).to eq(2)
    end

    it "refuses an unknown part" do
      bundle = load(host: { usage: { calls: 1 } })
      expect { bundle.command("/work") }.to raise_error(ArgumentError, /calls/)
    end
  end

  it "builds a before_tool_call event with the fields the real gate dispatches" do
    write_bundle
    bundle = load(host: { cwd: "/work" })
    call = { name: "read", path: "notes.md" }
    context = Samagotchi::Guardrails::Context.new(cwd: "/work", session_id: "test-session",
                                                  interface: :non_interactive)
    verdict = Samagotchi::Testing::Verdict.new(call: call)
    event = bundle.before_tool_call_event(call, iteration: 2, params: "read notes.md",
                                                context: context, verdict: verdict)

    dispatched = nil
    hooks = Samagotchi::Hooks::Registry.new
    hooks.register(:before_tool_call) { |payload| dispatched = payload.dup }
    gate = Samagotchi::Guardrails::Gate.new(hooks: hooks, context_for: ->(_turn) { context },
                                            tools: bundle.tools)
    gate.evaluate(call, context: Samagotchi::TurnContext.none, iteration: 2, params: "read notes.md", verdict: Samagotchi::Testing::Verdict.new(call: call))
    real_event = dispatched.slice(:type, :iteration, :call, :params, :blocked, :block_reason, :guardrail, :context,
                                  :targets)

    expect(event.keys).to eq(real_event.keys)
    expect(event.except(:guardrail)).to eq(real_event.except(:guardrail))
    expect(event[:guardrail]).to be_a(Samagotchi::Testing::Verdict)
  end

  it "explains when the gate doesn't dispatch before_tool_call" do
    write_bundle
    bundle = load
    gate = double(evaluate: nil)
    allow(Samagotchi::Guardrails::Gate).to receive(:new).and_return(gate)

    expect { bundle.before_tool_call_event({ name: "execute" }, params: "execute") }
      .to raise_error(ArgumentError, 'guardrails did not dispatch a before_tool_call event for "execute"')
  end

  it "refuses a key chi never sends in that event, and names the real ones" do
    write_bundle
    bundle = load

    expect { bundle.fire(:after_tool_call, tool: "read", out: "x") }
      .to raise_error(ArgumentError, "after_tool_call has no :out; chi sends iteration, tool, output, status, call, elapsed_ms, result, tool_id")
    # Missing keys, the runtime's and any key of an event chi doesn't know are fine.
    expect(bundle.fire(:before_turn, prompt: "x", author: "p:p_1")).to include(type: :before_turn, prompt: "x", author: "p:p_1")
    expect(bundle.fire(:made_up, out: "x")).to include(type: :made_up, out: "x")
  end

  it "refuses a value of a kind chi never sends in that event, and says what it sends" do
    write_bundle(plugin: plugin)
    bundle = load

    expect { bundle.fire(:after_generation, response: { session_id: "abc" }) }
      .to raise_error(ArgumentError, "after_generation's response: is String, not #{{ session_id: "abc" }.inspect}")
    expect { bundle.fire("after_turn", status: "ok", messages: "hi") }
      .to raise_error(ArgumentError, 'after_turn\'s status: is "completed" or "canceled", not "ok"; after_turn\'s messages: is Array, not "hi"')
    expect { bundle.after_turn([{ role: "model", content: "a" }], status: "done") }
      .to raise_error(ArgumentError, 'after_turn\'s status: is "completed" or "canceled", not "done"')
    expect { bundle.after_turn("a") }.to raise_error(ArgumentError, 'after_turn\'s messages: is Array, not "a"')
    # An entry of messages: in a shape chi doesn't store.
    expect { bundle.after_turn([{ role: "user", content: "q" }, { role: "assistant", content: "a" }]) }
      .to raise_error(ArgumentError, 'after_turn\'s messages[1][:role]: is "user" or "model" or "system" or "tool_response", not "assistant"')
    expect { bundle.fire(:before_turn, messages: [{ "role" => "user", "content" => "q" }]) }
      .to raise_error(ArgumentError, 'before_turn\'s messages[0]: has the keys "role", "content"; chi\'s keys are symbols, such as role: and content:')
    expect(bundle.cards).to be_empty # no hook ran

    # nil where chi sends nil.
    expect(bundle.fire(:before_turn, prompt: nil)).to include(prompt: nil)
    expect(bundle.fire(:before_tool_call, params: nil)).to include(params: nil)
  end

  it "records stop_turn and stop_generation in one list, in order, and apart" do
    write_bundle(plugin: plugin)
    bundle = load
    %w[cut stop cut].each { |text| bundle.fire(:generation_progress, text: text) }
    expect(bundle.stops.map { |stop| [stop.kind, stop.reason] }).to eq([[:generation, "cut"], [:turn, "stop"], [:generation, "cut"]])
    expect(bundle.turn_stops.map(&:reason)).to eq(["stop"])
    expect(bundle.generation_stops.size).to eq(2)
  end

  it "raises a hook's error after the fire (chi would log it), or collects it under lenient" do
    write_bundle(plugin: plugin.sub('chi.init("warming up")', "chi.on(:after_turn, priority: 200) { raise ArgumentError, 'flaky broke' }\n    chi.init(\"warming up\")"))
    bundle = load
    expect { bundle.fire(:generation_progress, text: "boom") }
      .to raise_error(Samagotchi::Testing::HookFailed, /plugin.rb \(bundle kit-test\) generation_progress hook raised on generation_progress: RuntimeError: broken stream hook/)
    expect { bundle.fire(:generation_progress, text: "boom") }.to raise_error(Samagotchi::Testing::HookFailed)
    expect { bundle.fire(:after_turn, status: "completed") }.to raise_error(Samagotchi::Testing::HookFailed, /plugin\.rb \(bundle kit-test\) after_turn hook.*flaky broke/)
    expect(bundle.cards.size).to eq(1) # the plugin's after_turn hook ran first all the same

    bundle.lenient { bundle.fire(:after_turn, status: "canceled") }
    expect(bundle.errors.map { |failure| failure.error.message }).to eq(["flaky broke"])
  end

  it "reports every failing hook in one HookFailed error" do
    write_bundle(plugin: plugin_with("chi.on(:after_turn) { raise 'first broke' }", "chi.on(:question_asked) { raise 'second broke' }",
                                     "chi.on(:after_turn, priority: 200) { raise 'third broke' }"))
    bundle = load

    expect { bundle.fire(:after_turn) }.to raise_error(Samagotchi::Testing::HookFailed) { |error|
      expect(error.failures.map { |failure| failure.error.message }).to eq(["first broke", "third broke"])
      expect(error.message).to include("first broke", "third broke")
      expect(error.cause.message).to eq("first broke")
    }
  end

  it "evaluates a tool call through a real Gate: the hooks vote on a recording Verdict, with context and targets" do
    write_bundle(plugin: plugin_with(<<~'RUBY'))
      chi.on(:before_tool_call) do |event|
        next unless event[:targets][:command].to_s.include?("rm")

        event[:guardrail].deny!("no rm in #{event[:context][:cwd]}", rule: "no-rm", advice: "use trash")
      end
    RUBY
    bundle = load(host: { cwd: "/work" })

    verdict = bundle.tool_call({ name: "execute", content: "rm -rf x" })
    expect(verdict).to be_a(Samagotchi::Testing::Verdict)
    expect(verdict).to be_deny
    expect(verdict.votes.map(&:to_h)).to eq([{ decision: :deny, reason: "no rm in /work", options: { rule: "no-rm", advice: "use trash" } }])
    expect(verdict.targets.command).to eq("rm -rf x")
    expect(bundle.tool_call({ name: "execute", content: "ls" })).to be_allow

    earlier = Samagotchi::Testing::Verdict.new(call: {}).deny!("other voter")
    expect(bundle.tool_call({ name: "execute", content: "rm x" }, verdict: earlier).reason).to eq("other voter")
  end

  it "fails the tool call when a fail-closed guardrail raises, which also denies" do
    write_bundle(plugin: plugin_with("chi.on(:before_tool_call, on_error: :fail_closed) { raise 'oops' }"))
    bundle = load
    expect { bundle.tool_call({ name: "read", path: "x" }) }.to raise_error(Samagotchi::Testing::HookFailed, /guardrail plugin\.rb \(bundle kit-test\).*oops/)
    verdict = bundle.lenient { bundle.tool_call({ name: "read", path: "x" }) }
    expect(verdict).to be_deny
  end

  it "records init tasks and runs them with the ctx, and stages replace_tools sets until applied" do
    write_bundle(plugin: <<~RUBY)
      class Plugin
        def register(chi)
          @chi = chi
          chi.init("indexing", provides_tools: true, timeout: 5) do |ctx|
            @chi.replace_tools { |set| set.tool("late", "a late tool") { |_args, _ctx| "late!" } }
            "1 tool"
          end
        end
      end
    RUBY
    bundle = load
    expect(bundle.inits.map { |init| [init.label, init.provides_tools, init.timeout] }).to eq([["indexing", true, 5.0]])
    expect(bundle.run_inits).to eq(["1 tool"])
    expect(bundle.staged_tools.size).to eq(1)
    expect(bundle.tools["late"]).to be_nil
    expect(bundle.apply_staged_tools!).to be true
    expect(bundle.tool("late")).to eq("late!")
  end

  it "answers ask_user and ask_model from queues, and records the requests" do
    write_bundle(plugin: <<~RUBY)
      class Plugin
        def register(chi)
          chi.command("/ask", "asks") do |_args, ctx|
            picked = ctx.ask_user(question: "which?", options: %w[a b], effects: { "b" => :spend })
            answer = ctx.ask_model(messages: ctx.messages, prompt: "why \#{picked&.fetch(:selected)}?", timeout: 5)
            "\#{picked&.fetch(:selected)}: \#{answer}"
          end
        end
      end
    RUBY
    bundle = load(host: { messages: [{ role: "user", content: "hello" }] })
    bundle.answer({ selected: "b" })
    bundle.model_answers << "because"
    expect(bundle.command("/ask")).to eq("b: because")
    expect(bundle.questions.map { |q| [q.question, q.options, q.hook] }).to eq([["which?", %w[a b], "plugin.rb (bundle kit-test)"]])
    # The tags as the plugin gave them, for a spec to assert.
    expect(bundle.questions.first.effects).to eq("b" => :spend)
    expect(bundle.model_requests.first.timeout).to eq(5.0)
    expect(bundle.model_requests.first.request.last[:content]).to include("why b?")

    expect { bundle.command("/ask") }.to raise_error(Samagotchi::Plugin::ModelError, /no model answer queued/)
  end

  it "asks no one for effects chi would refuse, as chi does: nil, nothing recorded" do
    write_bundle(plugin: <<~RUBY)
      class Plugin
        def register(chi)
          chi.command("/ask", "asks") do |_args, ctx|
            ctx.ask_user(question: "go on?", options: %w[Continue Stop], effects: { "Contniue" => :spend }).inspect
          end
        end
      end
    RUBY
    bundle = load
    bundle.answer({ selected: ["Continue"] })
    expect(bundle.command("/ask")).to eq("nil")
    expect(bundle.questions).to be_empty
    # The queued answer is still there for the next ask.
    expect(bundle.recorder.answers.size).to eq(1)
  end

  it "gives ctx.sessions the recording Sessions, with scripted answers" do
    write_bundle(plugin: <<~RUBY)
      class Plugin
        def register(chi)
          chi.command("/kids", "lists") { |_args, ctx| ctx.sessions.children(all: true).map { |c| c[:id] }.join(",") }
          chi.command("/poke", "sends") { |args, ctx| ctx.sessions.send(ctx.session_id, args) }
        end
      end
    RUBY
    bundle = load
    bundle.sessions.on(:children) { |all:| all ? [{ id: "c1" }, { id: "c2" }] : [] }
    expect(bundle.command("/kids")).to eq("c1,c2")
    expect(bundle.command("/poke hello")).to eq("test-session")
    expect(bundle.sessions.calls_to(:send).map(&:args)).to eq([%w[test-session hello]])
  end

  it "keeps the plugin's data and the debug log in the sandbox, and reads its config.yml" do
    write_bundle(plugin: "class Plugin; def register(chi) = nil; end")
    Samagotchi::Testing::Sandbox.with do |sandbox|
      sandbox.config("default" => { "model" => "kit-model" })
      bundle = load
      expect(bundle.sandbox).to be(sandbox)
      expect(bundle.ctx.data_dir).to start_with(sandbox.root)
      expect(Samagotchi::Config.get("default.model")).to eq("kit-model")
      expect(ENV["HOME"]).to start_with(sandbox.root)
    end
  end

  it "enters a sandbox of its own when none is current and leaves it at shutdown" do
    write_bundle(plugin: "class Plugin; def register(chi) = nil; end")
    home = ENV.fetch("XDG_STATE_HOME")
    bundle = load
    root = bundle.sandbox.root
    expect(ENV.fetch("XDG_STATE_HOME")).to start_with(root)
    bundle.shutdown
    expect(ENV.fetch("XDG_STATE_HOME")).to eq(home)
    expect(File.exist?(root)).to be false
  end

  it "keeps the plugin's instance and the chi.* calls #register made, in order, as made" do
    write_bundle(plugin: plugin)
    bundle = load
    expect(bundle.plugin).to be_a(bundle.namespace::Plugin)
    expect(bundle.declarations.map(&:name)).to eq(%i[command tool on on on init])
    tool = bundle.declarations[1]
    expect(tool.args).to eq(%w[shout shouts])
    expect(tool.options[:params]).to eq(text: { type: "string", required: true }, times: { type: "integer" })
  end

  it "loads a shipped bundle by name" do
    bundle = described_class.shipped("btw").tap { |b| loaded << b }
    expect(bundle.bundle_commands.map(&:name)).to eq(["/btw"])
  end
end
