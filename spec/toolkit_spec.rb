# frozen_string_literal: true

require "spec_helper"
require "samagotchi/toolkit"
require "samagotchi/tools/builtins"

RSpec.describe Samagotchi::Toolkit do
  let(:kits) { described_class.kits }
  let(:builtins) { Samagotchi::Tools::Builtins.default.names }

  # The built-ins +toolkit+ declares, in registry order.
  def declared(resolved)
    Samagotchi::Tools::Builtins.default.entries.select { |entry| resolved.declares?(entry) }.map(&:name)
  end

  describe "the built-in kits" do
    it "full declares every built-in" do
      expect(declared(described_class.new(name: "full").resolve(kits))).to eq(builtins)
    end

    it "lean leaves out the delegate, session, reminder and schedule tools" do
      resolved = described_class.new(name: "lean").resolve(kits)
      expect(builtins - declared(resolved)).to eq(%w[register_reminder cancel_reminder list_reminders
                                                     schedule_task list_schedules cancel_schedule list_sessions list_projects project_memory
                                                     send_note ask_session forward delegate delegate_result objectives plugin_reload])
      expect(resolved.fallback).to be_nil
    end

    it "child is lean with send_note, and removes memory_write, the delegate tools, ask_session, forward and plugin_reload " \
       "(unreachable)" do
      lean = declared(described_class.new(name: "lean").resolve(kits))
      resolved = described_class.new(name: "child").resolve(kits)
      child = declared(resolved)
      expect(child - lean).to eq(%w[send_note])
      expect(lean - child).to eq(%w[memory_write])
      expect(resolved.removed).to eq(%w[memory_write delegate delegate_result ask_session forward plugin_reload])
    end
  end

  describe "a plugin tool (chi.tool) and a layer's tool" do
    let(:registry) do
      Samagotchi::Tools::Builtins.registry.tap do |registry|
        registry.register("web_search", schema: { name: "web_search" }, handler: ->(*) {}, source: "web-search")
      end
    end

    def declares?(name, tool = "web_search", **changes)
      described_class.new(name: name, **changes).resolve(kits).declares?(registry[tool])
    end

    it "declares a plugin tool like a built-in: on full and by add:, not on a kit that doesn't list it" do
      expect(declares?("full")).to be(true)
      expect(declares?("lean")).to be(false)
      expect(declares?("child")).to be(false)
      expect(declares?("lean", add: ["web_search"])).to be(true)
      expect(declares?("full", remove: ["web_search"])).to be(false)
      config = described_class.kits(config: { "wide" => { "base" => "full", "remove" => ["delegate"] },
                                              "search" => { "base" => "lean", "add" => ["web_search"] } })
      expect(described_class.new(name: "wide").resolve(config).declares?(registry["web_search"])).to be(true)
      expect(described_class.new(name: "search").resolve(config).declares?(registry["web_search"])).to be(true)
    end

    it "keeps a layer's tool (forget_outputs) in every kit, unless removed" do
      %w[full lean child].each { |kit| expect(declares?(kit, "forget_outputs")).to be(true) }
      expect(declares?("lean", "forget_outputs", remove: ["forget_outputs"])).to be(false)
    end
  end

  # chi.tool(declare:): :always in every kit unless removed (a config kit
  # on lean too, which no per-kit add: reaches), :kit only by an add.
  describe "a plugin tool with declare:" do
    let(:registry) do
      Samagotchi::Tools::Builtins.registry.tap do |registry|
        registry.register("knowledge_search", schema: { name: "knowledge_search" }, handler: ->(*) {}, source: "k",
                                              declare: :always)
        registry.register("knowledge_add", schema: { name: "knowledge_add" }, handler: ->(*) {}, source: "k",
                                           declare: :kit)
      end
    end
    let(:config) { described_class.kits(config: { "nomcp" => { "base" => "lean", "groups" => [] } }) }

    def declares?(name, tool, **changes)
      described_class.new(name: name, **changes).resolve(config).declares?(registry[tool])
    end

    it "declares an :always tool on every kit, a config kit on lean too, unless it removes it" do
      %w[full lean child nomcp].each { |kit| expect(declares?(kit, "knowledge_search")).to be(true), kit }
      expect(declares?("lean", "knowledge_search", remove: ["knowledge_search"])).to be(false)
      removing = described_class.kits(config: { "quiet" => { "base" => "lean", "remove" => ["knowledge_search"] } })
      expect(described_class.new(name: "quiet").resolve(removing).declares?(registry["knowledge_search"])).to be(false)
    end

    it "declares a :kit tool only where a kit or the session adds it, on full too" do
      %w[full lean child nomcp].each { |kit| expect(declares?(kit, "knowledge_add")).to be(false), kit }
      expect(declares?("lean", "knowledge_add", add: ["knowledge_add"])).to be(true)
      expect(declares?("full", "knowledge_add", add: ["knowledge_add"])).to be(true)
      adding = described_class.kits(plugins: [described_class::Kit.new(name: "coord", base: "lean", add: ["knowledge_add"])])
      expect(described_class.new(name: "coord").resolve(adding).declares?(registry["knowledge_add"])).to be(true)
    end

    it "keeps full with an add a Resolved (not everything?), so the add is declared" do
      expect(described_class.new(name: "full").resolve(kits).everything?).to be(true)
      expect(described_class.new(name: "full", add: ["delegate"]).resolve(kits).everything?).to be(false)
    end
  end

  it "puts the session's own add and remove on top of its kit" do
    resolved = described_class.new(name: "lean", add: ["delegate"], remove: ["web_fetch"]).resolve(kits)
    expect(declared(resolved)).to include("delegate")
    expect(declared(resolved)).not_to include("web_fetch")
  end

  it "resolves a config kit through its base chain" do
    config = { "audit" => { "base" => "child", "add" => %w[web_fetch delegate] },
               "deep" => { "base" => "audit", "remove" => ["delegate"] } }
    deep = declared(described_class.new(name: "deep").resolve(described_class.kits(config: config)))
    expect(deep).to eq(declared(described_class.new(name: "child").resolve(kits)))
  end

  it "falls back to full for an unknown name or a cycle, and keeps its own name" do
    toolkit = described_class.new(name: "nope")
    resolved = toolkit.resolve(kits)
    expect(declared(resolved)).to eq(builtins)
    expect(resolved.fallback).to eq("no toolkit named nope")
    expect(toolkit.name).to eq("nope")

    looped = described_class.kits(config: { "a" => { "base" => "b" }, "b" => { "base" => "a" } })
    expect(described_class.new(name: "a").resolve(looped).fallback).to include("cycle (a → b → a)")
  end

  it "puts a config kit without a base (or base: ~) on full" do
    kits = described_class.kits(config: { "a" => { "base" => nil, "remove" => ["delegate"] }, "b" => { "add" => [] } })
    expect(declared(described_class.new(name: "a").resolve(kits))).to eq(builtins - ["delegate"])
    expect(declared(described_class.new(name: "b").resolve(kits))).to eq(builtins)
  end

  it "inherits group selectors through bases, and sorts and deduplicates explicit names and globs" do
    config = { "web" => { "base" => "lean", "groups" => %w[chrome db* chrome] },
               "web-child" => { "base" => "web" },
               "all" => { "base" => "web", "groups" => "all" } }
    kits = described_class.kits(config: config)

    expect(described_class.new(name: "web").resolve(kits).groups).to eq(%w[chrome db*])
    expect(described_class.new(name: "web-child").resolve(kits).groups).to eq(%w[chrome db*])
    expect(described_class.new(name: "all").resolve(kits).groups).to eq(["all"])
    expect(described_class::BUILTIN_KITS.fetch("full").groups).to eq(:all)
  end

  it "keeps the built-in child and coordinator bundle's child toolkits on all source groups" do
    plugins = [
      described_class::Kit.new(name: "coordinator", base: "lean", source: "coordinator"),
      described_class::Kit.new(name: "coding", base: "child", source: "coordinator")
    ]
    kits = described_class.kits(plugins: plugins)

    expect(%w[child coordinator coding].map { |name| described_class.new(name: name).resolve(kits).groups })
      .to eq(%i[all all all])
  end

  it "matches group selectors in the rules' grammar: any case, braces (extglob)" do
    expect(described_class.group_matches?(["Chrome"], "chrome")).to be(true)
    expect(described_class.group_matches?(["{db,chrome}*"], "chrome-dev")).to be(true)
    expect(described_class.group_matches?(["db*"], "chrome")).to be(false)
    expect(described_class.group_matches?(:all, "anything")).to be(true)
  end

  it "keeps a groups-only kit on full from resolving to everything" do
    kits = described_class.kits(config: { "chrome" => { "base" => "full", "groups" => ["chrome"] } })
    resolved = described_class.new(name: "chrome").resolve(kits)

    expect(resolved.everything?).to be(false)
    expect(resolved.all_core).to be(true)
    expect(resolved.groups).to eq(["chrome"])
    expect(described_class.new(name: "typo").resolve(kits).groups).to eq(:all)
  end

  it "refuses a config kit with a built-in's name or a bad shape" do
    errors = []
    kits = described_class.kits(config: { "lean" => { "base" => "full" }, "odd" => "lean" }, errors: errors)
    expect(kits["lean"].source).to eq("core")
    expect(kits).not_to have_key("odd")
    expect(errors).to eq(["toolkit.kits.lean: lean is a built-in toolkit",
                          "toolkit.kits.odd: expected {base:, add:, remove:, prompt:, groups:, description:}"])
  end

  it "has no review kit: toolkit.kits.review is a config kit like any" do
    expect(described_class::BUILTIN_KITS.keys).to eq(%w[full lean child])
    expect(described_class::BUILTIN_KITS).to be_frozen
    errors = []
    kits = described_class.kits(config: { "review" => { "base" => "lean", "description" => "Reading code" } }, errors: errors)
    expect(kits["review"]).to have_attributes(base: "lean", source: "config")
    expect(errors).to eq([])
  end

  it "loads a config kit with an unknown key and warns about the key (a typo, not a broken kit)" do
    errors = []
    kits = described_class.kits(config: { "audit" => { "base" => "lean", ftools: ["read"], remvoe: ["x"] } },
                                errors: errors)
    expect(kits["audit"].base).to eq("lean")
    expect(errors).to eq(["toolkit.kits.audit: unknown key ftools (a kit takes base:, add:, remove:, tools:, prompt:, groups:, description:)",
                          "toolkit.kits.audit: unknown key remvoe (a kit takes base:, add:, remove:, tools:, prompt:, groups:, description:)"])
  end

  it "doesn't let a plugin kit replace one already known" do
    plugin = described_class::Kit.new(name: "lean", tools: :all, source: "mine")
    expect(described_class.kits(plugins: [plugin])["lean"].source).to eq("core")
  end

  it "reads and writes the session file's form; nil and garbage read as none" do
    toolkit = described_class.new(name: "lean", add: ["delegate"], remove: [])
    expect(described_class.from_file(toolkit.to_file)).to eq(toolkit)
    expect(described_class.from_file(nil)).to be_nil
    expect(described_class.from_file({ "add" => [] })).to be_nil
    expect(described_class.from_file("child")).to eq(described_class.new(name: "child"))
    expect(described_class.of(nil)).to be_full
  end

  it "adds and removes a tool, always recorded: a remove after an add is hard, an add after a remove declares (D12)" do
    toolkit = described_class.new(name: "lean").adding("delegate").removing("web_fetch")
    expect(toolkit.label).to eq("lean +delegate -web_fetch")
    expect(toolkit.removing("delegate").adding("web_fetch")).to eq(described_class.new(name: "lean", add: ["web_fetch"],
                                                                                       remove: ["delegate"]))
    resolved = described_class.new(name: "lean").adding("delegate").removing("delegate").resolve(kits)
    expect(resolved.removed).to eq(["delegate"])
    resolved = described_class.new(name: "lean").removing("delegate").adding("delegate").resolve(kits)
    expect(resolved.added).to eq(["delegate"])
    expect(resolved.removed).to eq([])
  end

  it "costs a full prompt re-read when the declared names change" do
    expect(described_class.cache_cost(%w[a b], %w[a b])).to be_nil
    expect(described_class.cache_cost(%w[a b], %w[a])).to eq(:full)
  end

  describe "a kit's prompt text" do
    let(:config) do
      { "terse" => { "base" => "lean", "prompt" => "  - Be concise\n- Show paths  \n" },
        "audit" => { "base" => "terse", "add" => ["web_fetch"] },
        "plain" => { "base" => "terse", "prompt" => "" },
        "loud" => { "prompt" => "Say more." } }
    end
    let(:kits) { described_class.kits(config: config) }

    def resolved(name, **changes) = described_class.new(name: name, **changes).resolve(kits)

    it "resolves stripped, is inherited through a base, and \"\" clears it" do
      expect(resolved("terse").prompt).to eq("- Be concise\n- Show paths")
      expect(resolved("audit").prompt).to eq("- Be concise\n- Show paths")
      expect(resolved("plain").prompt).to be_nil
      expect(resolved("lean").prompt).to be_nil
      expect(resolved("nope").prompt).to be_nil
    end

    it "is kept by the session's own add and remove" do
      expect(resolved("terse", add: ["delegate"], remove: ["web_fetch"]).prompt).to eq("- Be concise\n- Show paths")
    end

    it "keeps a kit on full's tools from reading as full (everything?), and it declares every built-in" do
      loud = resolved("loud")
      expect(loud.everything?).to be(false)
      expect(loud.prompt).to eq("Say more.")
      expect(declared(loud)).to eq(builtins)
      expect(resolved("full").everything?).to be(true)
    end

    it "loads a config kit without a prompt that isn't text or is too long, with a line saying why" do
      errors = []
      kits = described_class.kits(config: { "a" => { "base" => "lean", "prompt" => ["x"] },
                                            "b" => { "base" => "lean", "prompt" => "x" * 2001 },
                                            "c" => { "base" => "lean", "prompt" => "x" * 2000 } }, errors: errors)
      expect(kits["a"].prompt).to be_nil
      expect(kits["b"].prompt).to be_nil
      expect(kits["c"].prompt.length).to eq(2000)
      expect(errors).to eq(["toolkit.kits.a: prompt must be text; the kit loads without it",
                            "toolkit.kits.b: prompt is over 2000 characters; the kit loads without it"])
    end

    # A session saved on it before the typo (no new one starts on it:
    # .check_new!) never reaches wider than written: no group at all.
    it "loads a config kit whose groups aren't a name or a list of them reaching no group, with a line saying why" do
      errors = []
      kits = described_class.kits(config: { "a" => { "base" => "lean", "groups" => { "chrome" => true } },
                                            "b" => { "base" => "lean", "groups" => [{ "x" => 1 }] },
                                            "c" => { "base" => "lean", "groups" => ["chrome", :db] } }, errors: errors)
      expect([kits["a"].groups, kits["b"].groups, kits["c"].groups]).to eq([[], [], %w[chrome db]])
      expect(described_class.resolve_kit("a", kits).reaches_group?("chrome")).to be(false)
      expect(errors).to eq(["toolkit.kits.a: groups must be a list of group names or globs; " \
                            "the kit reaches no tool-index group until it is fixed",
                            "toolkit.kits.b: groups must be a list of group names or globs; " \
                            "the kit reaches no tool-index group until it is fixed"])
    end

    describe ".check_new!" do
      let(:config) do
        { "typo" => { "base" => "lean", "groups" => { "chrome" => true } },
          "derived" => { "base" => "typo", "add" => ["delegate"] },
          "listed" => { "base" => "lean", "groups" => ["chrome"] },
          "inherits" => { "base" => "listed" } }
      end

      def check(name, add: []) = described_class.check_new!(described_class.new(name: name, add: add), config: config)

      it "refuses a new session on a config kit whose groups aren't a name or a list, naming the kit and the reason" do
        expect { check("typo") }.to raise_error(
          Samagotchi::Toolkit::Refused,
          "toolkit.kits.typo: groups must be a list of group names or globs; fix config.yml to start a session on toolkit typo"
        )
      end

      it "refuses one on a kit that builds on it, naming the kit at fault" do
        expect { check("derived", add: ["execute"]) }.to raise_error(
          Samagotchi::Toolkit::Refused,
          "toolkit.kits.typo: groups must be a list of group names or globs; " \
          "fix config.yml to start a session on toolkit derived"
        )
      end

      it "takes a valid list, an omitted groups (its base's), a built-in, an unknown name and a cycle" do
        expect(check("listed").name).to eq("listed")
        expect(check("inherits").name).to eq("inherits")
        expect(check("lean").name).to eq("lean")
        expect(check("nosuch").name).to eq("nosuch")
        cycle = { "a" => { "base" => "b" }, "b" => { "base" => "a" } }
        expect(described_class.check_new!(described_class.new(name: "a"), config: cycle).name).to eq("a")
        expect(described_class.check_new!(nil, config: config)).to be_nil
      end
    end

    describe "Explained" do
      def explained(name)
        Samagotchi::Toolkit::Explained.new(toolkit: Samagotchi::Toolkit.new(name: name), resolved: resolved(name),
                                           declared: [], left_out: [], pending: false)
      end

      it "has a prompt key that differs when only the text differs" do
        expect(explained("terse").prompt_key).not_to eq(explained("lean").prompt_key)
        expect(explained("terse").prompt_key).to eq(explained("audit").prompt_key)
      end

      it "puts the text in the UIs' summary only when the kit has one" do
        expect(explained("terse").summary).to include(name: "terse", prompt: "- Be concise\n- Show paths")
        expect(explained("lean").summary).not_to have_key(:prompt)
        expect(explained("full").summary).to be_nil
      end
    end
  end

  describe "a kit's description" do
    it "loads stripped description text without putting it into the resolved prompt" do
      errors = []
      kits = described_class.kits(config: { "web" => { "base" => "lean", "description" => "  Browse pages  " } },
                                  errors: errors)
      expect(kits["web"].description).to eq("Browse pages")
      expect(kits["web"].description).to be_frozen
      expect(described_class.new(name: "web").resolve(kits).prompt).to be_nil
      explained = lambda do |name|
        toolkit = described_class.new(name: name)
        described_class::Explained.new(toolkit: toolkit, resolved: toolkit.resolve(kits), declared: [],
                                       left_out: [], pending: false)
      end
      expect(explained.call("web").prompt_key).to eq(explained.call("lean").prompt_key)
      expect(errors).to be_empty
    end

    it "loads without a non-text or overlong description, with one line naming the problem" do
      errors = []
      kits = described_class.kits(config: { "odd" => { "description" => ["text"] },
                                            "long" => { "description" => "x" * 301 },
                                            "limit" => { "description" => "x" * 300 } }, errors: errors)
      expect(kits["odd"].description).to be_nil
      expect(kits["long"].description).to be_nil
      expect(kits["limit"].description.length).to eq(300)
      expect(errors).to eq(["toolkit.kits.odd: description must be text; the kit loads without it",
                            "toolkit.kits.long: description is over 300 characters; the kit loads without it"])
    end
  end

  describe "a closed kit (tools:)" do
    it "resolves closed with no warning, with no base and no group default beyond []" do
      errors = []
      kits = described_class.kits(config: { "nano" => { "tools" => %w[execute task_wait] } }, errors: errors)
      resolved = described_class.new(name: "nano").resolve(kits)
      expect(resolved.closed).to be(true)
      expect(resolved.all_core).to be(false)
      expect(resolved.core).to eq(%w[execute task_wait])
      expect(resolved.groups).to eq([])
      expect(resolved.fallback).to be_nil
      expect(resolved.everything?).to be(false)
      expect(resolved.reaches_rest?).to be(false)
      expect(errors).to eq([])
    end

    it "keeps built-ins open: lean's tools: list is not a closed kit" do
      lean = described_class.new(name: "lean").resolve(described_class.kits)
      expect(lean.closed).to be(false)
      expect(lean.reaches_rest?).to be(true)
      expect(lean.everything?).to be(false)
    end

    it "refuses base: and tools: together, and leaves the kit out" do
      errors = []
      kits = described_class.kits(config: { "mix" => { "base" => "lean", "tools" => ["execute"] } }, errors: errors)
      expect(kits["mix"]).to be_nil
      expect(errors).to eq(["toolkit.kits.mix: base: and tools: together"])
    end

    it "warns about a tools: that isn't a list and leaves the kit out" do
      errors = []
      kits = described_class.kits(config: { "odd" => { "base" => "lean", "tools" => { "execute" => true } },
                                            "nil" => { "tools" => nil } }, errors: errors)
      expect(kits["odd"]).to be_nil
      expect(kits["nil"]).to be_nil
      expect(errors).to eq(["toolkit.kits.odd: base: and tools: together",
                            "toolkit.kits.nil: tools must be a list of tool names"])
    end

    it "keeps a kit on a closed base closed, with add: and remove: applied to the list" do
      errors = []
      kits = described_class.kits(config: { "nano" => { "tools" => %w[execute task_wait] },
                                            "nano-child" => { "base" => "nano", "add" => ["read"] },
                                            "pruned" => { "base" => "nano", "remove" => ["execute"] },
                                            "leaf" => { "base" => "nano", "remove" => ["read"] } }, errors: errors)
      child = described_class.new(name: "nano-child").resolve(kits)
      expect(child.closed).to be(true)
      expect(child.core).to eq(%w[execute task_wait])
      expect(child.added).to eq(["read"])
      expect(child.removed).to eq([])
      expect(child.reaches_rest?).to be(false)

      pruned = described_class.new(name: "pruned").resolve(kits)
      expect(pruned.closed).to be(true)
      expect(pruned.removed).to eq(["execute"])
      leaf = described_class.new(name: "leaf").resolve(kits)
      expect(leaf.removed).to eq(["read"])
      expect(errors).to eq([])
    end

    it "defaults groups to [] with a base-less closed kit and inherits them through a base" do
      kits = described_class.kits(config: { "nano" => { "tools" => ["execute"] },
                                            "nano-child" => { "base" => "nano" } })
      expect(described_class.new(name: "nano").resolve(kits).groups).to eq([])
      expect(described_class.new(name: "nano-child").resolve(kits).groups).to eq([])
      kits = described_class.kits(config: { "nano" => { "tools" => ["execute"], "groups" => ["chrome"] } })
      expect(described_class.new(name: "nano").resolve(kits).groups).to eq(["chrome"])
    end

    it "ignores find_tools without call_tool, with a line" do
      errors = []
      kits = described_class.kits(config: { "odd" => { "tools" => %w[execute find_tools] } }, errors: errors)
      expect(kits["odd"].tools).to eq(["execute"])
      expect(errors).to eq(["toolkit.kits.odd: find_tools is ignored without call_tool"])
    end

    it "keeps find_tools with call_tool listed, declared by the index" do
      kits = described_class.kits(config: { "lazy" => { "tools" => %w[execute find_tools call_tool] } })
      resolved = described_class.new(name: "lazy").resolve(kits)
      expect(resolved.core).to eq(%w[execute find_tools call_tool])
      expect(resolved.reaches_rest?).to be(true)
    end
  end

  describe "a new session refused by check_new! on a broken closed kit" do
    let(:config) do
      { "nano" => { "tools" => %w[execute task_wait] },
        "bad-base" => { "base" => "lean", "tools" => ["execute"] },
        "bad-list" => { "tools" => "execute" },
        "nano-child" => { "base" => "nano" } }
    end

    it "refuses base: + tools: together and a tools: that isn't a list" do
      expect { described_class.check_new!(described_class.new(name: "bad-base"), config: config) }
        .to raise_error(Samagotchi::Toolkit::Refused,
                        "toolkit.kits.bad-base: base: and tools: together; fix config.yml to start a session on toolkit bad-base")
      expect { described_class.check_new!(described_class.new(name: "bad-list"), config: config) }
        .to raise_error(Samagotchi::Toolkit::Refused,
                        "toolkit.kits.bad-list: tools must be a list of tool names; fix config.yml to start a session on toolkit bad-list")
    end

    it "takes a valid tools: kit and a kit on a closed base" do
      expect(described_class.check_new!(described_class.new(name: "nano"), config: config).name).to eq("nano")
      expect(described_class.check_new!(described_class.new(name: "nano-child"), config: config).name)
        .to eq("nano-child")
    end
  end

  describe ".configured" do
    around do |example|
      keys = %w[SAMAGOTCHI_TOOLKIT_DEFAULT SAMAGOTCHI_TOOLKIT_CHILD]
      saved = keys.to_h { |key| [key, ENV.delete(key)] }
      example.run
    ensure
      saved.each { |key, value| ENV[key] = value }
    end

    def configured = [described_class.configured.name, described_class.configured(delegate: true).name]

    def stub_toolkit_keys(value)
      allow(Samagotchi::Config).to receive(:get).and_call_original
      %w[toolkit.default toolkit.child].each { |key| allow(Samagotchi::Config).to receive(:get).with(key).and_return(value) }
    end

    it "is lean, and child for a delegate child, with the keys unset" do
      expect(configured).to eq(%w[lean child])
    end

    it "is the same with a blank value as with none" do
      ["", "  ", nil].each do |blank|
        stub_toolkit_keys(blank)
        expect(configured).to eq(%w[lean child]), blank.inspect
      end
    end

    it "is the key's own value once set, each key apart" do
      ENV["SAMAGOTCHI_TOOLKIT_DEFAULT"] = "full"
      expect(configured).to eq(%w[full child])
      ENV["SAMAGOTCHI_TOOLKIT_CHILD"] = "full"
      expect(configured).to eq(%w[full full])
    end

    it "leaves the readings that mean every tool on full: no saved kit, an unknown one, a kit without a base" do
      expect(described_class.of(nil)).to be_full
      expect(described_class.new(name: "gone").resolve(kits)).to have_attributes(name: "full", all_core: true)
      own = described_class.kits(config: { "mine" => { "remove" => ["delegate"] } })
      expect(described_class.new(name: "mine").resolve(own)).to have_attributes(all_core: true, removed: ["delegate"])
    end
  end

  it "builds a new session's toolkit from the flags, on config's default without --toolkit" do
    expect(described_class.from_flags).to be_nil
    expect(described_class.from_flags(name: "lean", add: ["delegate,send_note"], remove: ["send_note"]))
      .to eq(described_class.new(name: "lean", add: ["delegate"], remove: ["send_note"]))
    allow(Samagotchi::Config).to receive(:get).and_call_original
    allow(Samagotchi::Config).to receive(:get).with("toolkit.default").and_return("child")
    expect(described_class.from_flags(add: ["delegate"])).to eq(described_class.new(name: "child", add: ["delegate"]))
  end
end
