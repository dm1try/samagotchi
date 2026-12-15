# frozen_string_literal: true

require "spec_helper"
require "samagotchi/engine"
require "samagotchi/plugin/api"
require "samagotchi/plugin/loader"
require "support/test_kernel"

# A plugin's toolkits (chi.toolkit) and its ctx.toolkit / ctx.use_toolkit.
RSpec.describe "Plugin toolkits" do
  describe "chi.toolkit" do
    let(:kits) { [] }
    let(:registries) { Samagotchi::Plugin::Registries.new(commands: nil, tools: nil, hooks: nil, toolkits: kits) }

    def api(bundle = "mine", reload: false)
      Samagotchi::Plugin::Api.new(bundle: bundle, label: "plugin.rb (bundle #{bundle})", registries: registries, reload: reload)
    end

    it "declares a toolkit on a base when the plugin's register returns" do
      chi = api
      chi.toolkit("audit", base: "lean", add: ["delegate"], remove: ["web_fetch"])
      expect(kits).to be_empty
      chi.commit!
      expect(kits).to eq([Samagotchi::Toolkit::Kit.new(name: "audit", base: "lean", add: ["delegate"], remove: ["web_fetch"],
                                                       source: "mine")])
      expect(chi.counts[:toolkits]).to eq(1)
    end

    it "declares a toolkit with a prompt text; one that isn't text or is too long is a load error" do
      chi = api
      chi.toolkit("coding", base: "child", prompt: "- Be concise\n")
      chi.commit!
      expect(kits.last).to eq(Samagotchi::Toolkit::Kit.new(name: "coding", base: "child", prompt: "- Be concise", source: "mine"))
      expect(kits.last.prompt).to eq("- Be concise")
      expect { api.toolkit("odd", base: "lean", prompt: :concise) }.to raise_error(ArgumentError, "toolkit odd: prompt must be text")
      expect { api.toolkit("long", base: "lean", prompt: "x" * 2001) }
        .to raise_error(ArgumentError, "toolkit long: prompt is over 2000 characters")
    end

    it "declares an optional description for classification, but rejects invalid text" do
      chi = api
      chi.toolkit("web", base: "lean", description: "  Browsing websites  ")
      chi.commit!
      expect(kits.last.description).to eq("Browsing websites")

      expect { api.toolkit("odd", base: "lean", description: :browsing) }
        .to raise_error(ArgumentError, "toolkit odd: description must be text")
      expect { api.toolkit("long", base: "lean", description: "x" * 301) }
        .to raise_error(ArgumentError, "toolkit long: description is over 300 characters")
    end

    it "accepts source group names and globs without changing inherited defaults" do
      chi = api
      chi.toolkit("web", base: "lean", groups: %w[chrome db* chrome])
      chi.toolkit("all", base: "web", groups: :all)
      chi.commit!

      expect(kits.map(&:groups)).to eq([%w[chrome db*], :all])
    end

    it "refuses groups that aren't a name or a list (a map) like a bad prompt" do
      expect { api.toolkit("odd", base: "lean", groups: { "chrome" => true }) }
        .to raise_error(ArgumentError, "toolkit odd: groups must be a list of group names or globs")
      expect { api.toolkit("odd", base: "lean", groups: [{ "chrome" => true }]) }
        .to raise_error(ArgumentError, "toolkit odd: groups must be a list of group names or globs")
    end

    it "refuses chi's own names, another bundle's, a twice-declared one and a bad name" do
      expect { api.toolkit("lean", base: "full") }.to raise_error(ArgumentError, "toolkit lean is chi's own")
      first = api("other")
      first.toolkit("audit", base: "lean")
      first.commit!
      expect { api.toolkit("audit", base: "lean") }.to raise_error(ArgumentError, "toolkit audit is already declared (other)")
      twice = api
      twice.toolkit("x", base: "lean")
      expect { twice.toolkit("x", base: "lean") }.to raise_error(ArgumentError, "toolkit x is declared twice")
      expect { api.toolkit("Bad Name", base: "lean") }.to raise_error(ArgumentError, /must be a-z/)
    end

    it "allows a reload build of the same bundle to redeclare its own toolkit" do
      first = api
      first.toolkit("audit", base: "lean")
      first.commit!

      reloading = api("mine", reload: true)
      reloading.toolkit("audit", base: "lean", prompt: "new")
      expect { reloading.commit! }.not_to raise_error
    end

    it "still refuses an already declared toolkit in a normal build" do
      first = api("other")
      first.toolkit("audit", base: "lean")
      first.commit!

      expect { api.toolkit("audit", base: "lean") }
        .to raise_error(ArgumentError, "toolkit audit is already declared (other)")
    end

    it "refuses another bundle's toolkit name during a reload build" do
      first = api("other")
      first.toolkit("audit", base: "lean")
      first.commit!

      reloading = api
      expect { reloading.toolkit("audit", base: "lean") }
        .to raise_error(ArgumentError, "toolkit audit is already declared (other)")
    end
  end

  describe "ctx.use_toolkit (Engine#use_toolkit)" do
    let(:engine) { Samagotchi::Engine.new(client: test_client, kernel: test_kernel, profile: "gemma4") }
    let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd) }
    let(:ctx) do
      Samagotchi::Plugin::Context.new(bundle: "mine", label: "plugin.rb (bundle mine)", settings: {}, host: engine.send(:plugin_host))
    end
    let(:events) { [] }

    before do
      allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
      engine.session = session
      allow(engine).to receive(:announce_or_hold) { |event| events << event }
    end

    it "stages a known toolkit before the first model reply, saved and announced with the chip's summary" do
      expect(ctx.toolkit).to eq("full")
      expect(ctx.use_toolkit("lean")).to be(true)
      expect(ctx.toolkit).to eq("lean")
      expect(Samagotchi::Session.load(session.id).toolkit).to eq(Samagotchi::Toolkit.new(name: "lean"))
      expect(Samagotchi::Session.load(session.id).toolkit_origin).to eq("chosen")
      expect(events.last).to include(type: :hook_notice, hook: "toolkit", text: "toolkit: lean from the next turn's start")
      expect(events.last[:toolkit]).to include(name: "lean", label: "lean")

      session.toolkit_origin = "default"
      expect(ctx.use_toolkit("lean")).to be(true)
      expect(Samagotchi::Session.load(session.id).toolkit_origin).to eq("chosen")
    end

    it "saves the same kit chosen again as chosen over a kept unknown origin (a newer chi's)" do
      session.toolkit = Samagotchi::Toolkit.new(name: "lean")
      kept = Samagotchi::Session.from_h(session.to_h.merge("toolkit_origin" => "future"))
      engine.session = kept
      expect(ctx.use_toolkit("lean")).to be(true)
      saved = File.join(Samagotchi::Session.default_state_dir, "#{kept.id}.json")
      expect(JSON.parse(File.read(saved))["toolkit_origin"]).to eq("chosen")
    end

    it "reads the tools the next turn declares" do
      expect(ctx.declared_tools).to include("delegate")
      session.toolkit = Samagotchi::Toolkit.new(name: "full", remove: ["delegate"])
      expect(ctx.declared_tools).not_to include("delegate")
      expect(ctx.declared_tools).to include("send_note")
    end

    it "refuses after a model reply and while a turn runs, and an unknown name raises" do
      session.messages << { role: "model", content: "hi" }
      expect(ctx.use_toolkit("lean")).to be(false)
      session.messages.clear
      allow(engine).to receive(:turn_running?).and_return(true)
      expect(ctx.use_toolkit("lean")).to be(false)
      expect(session.toolkit).to be_nil
      expect { ctx.use_toolkit("nope") }.to raise_error(ArgumentError, "no toolkit named nope")
    end
  end

  describe "chi.toolkit's tools:" do
    let(:kits) { [] }
    let(:registries) { Samagotchi::Plugin::Registries.new(commands: nil, tools: nil, hooks: nil, toolkits: kits) }

    def api(bundle = "mine", reload: false)
      Samagotchi::Plugin::Api.new(bundle: bundle, label: "plugin.rb (bundle #{bundle})", registries: registries, reload: reload)
    end

    it "declares a closed kit with tools:, no base, and commits it" do
      chi = api
      chi.toolkit("web", tools: %w[read web_fetch], description: "Browsing websites")
      chi.commit!

      expect(kits).to eq([Samagotchi::Toolkit::Kit.new(name: "web", base: nil, tools: %w[read web_fetch],
                                                       source: "mine", description: "Browsing websites", closed: true)])
    end

    it "is refused with base: and tools: together" do
      expect { api.toolkit("web", base: "lean", tools: ["read"]) }
        .to raise_error(ArgumentError, "toolkit web: base: and tools: together")
      expect { api.toolkit("web", base: :lean, tools: ["read"]) }
        .to raise_error(ArgumentError, "toolkit web: base: and tools: together")
    end

    it "is refused with neither base: nor tools:" do
      expect { api.toolkit("web") }
        .to raise_error(ArgumentError, "toolkit web: needs one of base: or tools:")
    end

    it "is refused a tools: that isn't a list" do
      expect { api.toolkit("web", tools: { "read" => true }) }
        .to raise_error(ArgumentError, "toolkit web: tools must be a list of tool names")
      expect { api.toolkit("web", tools: nil, base: nil) }
        .to raise_error(ArgumentError, "toolkit web: needs one of base: or tools:")
    end

    it "ignores find_tools without call_tool, with a warning, keeping the kit" do
      allow(Samagotchi::Log).to receive(:warn).and_call_original
      chi = api
      chi.toolkit("web", tools: %w[read find_tools])
      chi.commit!

      expect(kits).to eq([Samagotchi::Toolkit::Kit.new(name: "web", base: nil, tools: ["read"], source: "mine", closed: true)])
      expect(Samagotchi::Log).to have_received(:warn).with(:plugins, "toolkit_tools_find_tools",
                                                           bundle: "mine", code_hash: nil,
                                                           msg: "chi.toolkit web (mine): find_tools is ignored without call_tool")
    end

    it "keeps find_tools with call_tool listed" do
      chi = api
      chi.toolkit("web", tools: %w[read find_tools call_tool])
      chi.commit!

      expect(kits).to eq([Samagotchi::Toolkit::Kit.new(name: "web", base: nil, tools: %w[read find_tools call_tool],
                                                       source: "mine", closed: true)])
    end

    it "resolves closed and inherits closed through a closed config base" do
      chi = api
      chi.toolkit("web", base: "nano")
      chi.commit!

      config = { "nano" => { "tools" => ["execute"] } }
      resolved_kits = Samagotchi::Toolkit.kits(config: config, plugins: kits)
      expect(Samagotchi::Toolkit.new(name: "web").resolve(resolved_kits).closed).to be(true)
    end
  end
end
