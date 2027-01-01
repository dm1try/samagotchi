# frozen_string_literal: true

require "json"
require "samagotchi/commands/registry"
require "samagotchi/session_commands"
require "samagotchi/plugin/loader"

RSpec.describe Samagotchi::Commands::Registry do
  subject(:registry) { described_class.new }

  it "looks a line up by its name, alone or with arguments" do
    entry = registry.register("/hello", "say hello")
    expect(registry.lookup("/hello")).to be(entry)
    expect(registry.lookup("  /hello world ")).to be(entry)
    expect(registry.lookup("/hellox")).to be_nil
    expect(registry.lookup("/hello\nworld")).to be(entry)
    expect(registry.lookup("/hello\tworld")).to be(entry)
    expect(entry.id).to eq(:hello)
    expect(entry.source).to eq("core")
  end

  it "takes a custom match, first registered wins" do
    first = registry.register("!rollback", "roll back", id: :rollback)
    registry.register("!", "shell", id: :shell, match: ->(text) { text.start_with?("!") })
    expect(registry.lookup("!rollback")).to be(first)
    expect(registry.lookup("!ls").id).to eq(:shell)
  end

  it "never looks up a local entry, but offers it for completion in its UIs" do
    registry.register("/model", "model")
    registry.register("/stats", "stats", local: true)
    registry.register("/detach", "detach", local: true, uis: [:attached])
    registry.register("/cut", "cut", local: true, uis: [:web])
    registry.register("!", "shell", match: ->(text) { text.start_with?("!") })
    expect(registry.command?("/stats")).to be(false)
    expect(registry.completions(:attached)).to eq(%w[/detach /model /stats])
    expect(registry.completions(:web)).to eq(%w[/cut /model /stats])
  end

  it "refuses a second entry with the same name, and a frozen registry refuses any" do
    registry.register("/a", "a")
    expect { registry.register("/a", "again") }.to raise_error(ArgumentError, /already registered/)
    registry.freeze
    expect { registry.register("/b", "b") }.to raise_error(FrozenError)
  end

  it "lets core give a name one UI entry and one session entry, each with its own match; nothing more" do
    registry.register("/r", "set", match: ->(text) { text.start_with?("/r ") }) { |_text| nil }
    registry.register("/r", "show", local: true, match: ->(text) { text == "/r" })
    expect(registry.lookup("/r off")&.description).to eq("set")
    expect(registry.lookup_local("/r")&.description).to eq("show")
    expect(registry.completions(:attached)).to eq(%w[/r])
    expect { registry.register("/r", "third", local: true) }.to raise_error(ArgumentError, /already registered/)
    registry.register("/p", "a bundle's", source: "plug")
    expect { registry.register("/p", "local", local: true, source: "plug") }.to raise_error(ArgumentError, /already registered/)
    expect { registry.register("/p", "core's", local: true) }.to raise_error(ArgumentError, /already registered/)
  end

  describe "#unknown_command_word? and #unknown_command_hint" do
    let(:builtins) { Samagotchi::SessionCommandCatalog.builtin_registry }

    it "hints a close name for a typo of a command" do
      expect(builtins.unknown_command_word?("/modle")).to be(true)
      expect(builtins.unknown_command_hint("/modle")).to eq("Unknown command /modle. Did you mean /model? /help lists the commands.")
    end

    it "hints without a name when nothing is close" do
      expect(builtins.unknown_command_hint("/xyz")).to eq("Unknown command /xyz. /help lists the commands.")
    end

    it "is nil for a command, a command with arguments, and anything that is a prompt" do
      expect(builtins.unknown_command_hint("/model")).to be_nil
      expect(builtins.unknown_command_hint("/model x")).to be_nil
      expect(builtins.unknown_command_hint("/foo bar")).to be_nil
      expect(builtins.unknown_command_hint("/usr/bin/env")).to be_nil
      expect(builtins.unknown_command_hint("!ls")).to be_nil
      expect(builtins.unknown_command_hint("hello")).to be_nil
      expect(builtins.unknown_command_hint("")).to be_nil
    end

    it "is nil for a local command (the UI runs it) and for a bundle's command" do
      registry.register("/hello", "greet", source: "sample-plugin")
      registry.register("/stats", "stats", local: true)
      expect(registry.unknown_command_hint("/hello")).to be_nil
      expect(registry.unknown_command_hint("/stats")).to be_nil
      expect(registry.unknown_command_hint("/helo")).to eq("Unknown command /helo. Did you mean /hello? /help lists the commands.")
    end
  end

  describe "#listing and .from_listing (a snapshot's commands)" do
    it "lists each entry for a UI without an Engine" do
      registry.register("/hello", "greet", anytime: true, source: "sample-plugin")
      registry.register("/detach", "detach", local: true, uis: [:attached])
      expect(registry.listing).to eq([
        { name: "/hello", description: "greet", anytime: true, mid_turn: "anytime", local: false, uis: nil, source: "sample-plugin" },
        { name: "/detach", description: "detach", local: true, anytime: false, mid_turn: "refuse", uis: ["attached"], source: "core" }
      ])
    end

    it "lists a line's own mid-turn policy as depends, not anytime" do
      registry.register("/show", "show or set", mid_turn: ->(text) { text == "/show" ? :anytime : :refuse })
      expect(registry.listing.first).to include(anytime: false, mid_turn: "depends")
    end

    it "takes a listed mid_turn, an older worker's anytime alone, and refuses depends or an unknown one" do
      base = described_class.new
      listing = [{ name: "/a", mid_turn: "anytime" }, { name: "/b", anytime: true }, { name: "/c", mid_turn: "depends" },
                 { name: "/d", mid_turn: "later" }, { name: "/e" }]
      rebuilt = described_class.from_listing(JSON.parse(JSON.generate(listing)), base: base)
      expect(%w[/a /b /c /d /e].map { |line| rebuilt.mid_turn(line) }).to eq(%i[anytime anytime refuse refuse refuse])
    end

    it "keeps the base's entries (their match) and adds the listed ones it lacks, JSON keys too" do
      base = Samagotchi::SessionCommandCatalog.builtin_registry
      listing = JSON.parse(JSON.generate(base.listing + [{ name: "/hello", description: "greet", anytime: true,
                                                           local: false, uis: nil, source: "sample-plugin" }]))
      rebuilt = described_class.from_listing(listing, base: base)

      expect(rebuilt.lookup("!ls").id).to eq(:shell)
      expect(rebuilt.lookup("/model x").id).to eq(:model)
      hello = rebuilt.lookup("/hello again")
      expect([hello.name, hello.anytime, hello.source]).to eq(["/hello", true, "sample-plugin"])
      expect(rebuilt.lookup("/foo")).to be_nil
      expect(rebuilt.completions(:attached)).to include("/hello", "/detach")
      expect(base.lookup("/hello")).to be_nil
    end
  end

  describe "#mid_turn (what a line does while a turn runs)" do
    it "is the entry's, :refuse by default and for a line no command answers" do
      registry.register("/side", "side", anytime: true)
      registry.register("/set", "set")
      registry.register("/stats", "stats", local: true)
      expect(registry.mid_turn(" /side q ")).to eq(:anytime)
      expect(registry.mid_turn("/set x")).to eq(:refuse)
      expect(registry.mid_turn("/stats")).to eq(:refuse)
      expect(registry.mid_turn("hello")).to eq(:refuse)
      expect(registry.lookup("/side").anytime).to be(true)
      expect(registry.lookup("/set").anytime).to be(false)
    end

    it "asks the entry's lambda with the stripped line" do
      seen = []
      registry.register("/show", "show or set", mid_turn: lambda { |text|
        seen << text
        text == "/show" ? :anytime : :refuse
      })
      expect([registry.mid_turn(" /show "), registry.mid_turn("/show x")]).to eq(%i[anytime refuse])
      expect(seen).to eq(["/show", "/show x"])
      expect(registry.lookup("/show").anytime).to be(false)
    end
  end

  describe "the built-ins (SessionCommandCatalog.builtin_registry)" do
    let(:builtins) { Samagotchi::SessionCommandCatalog.builtin_registry }

    it "runs the show forms mid-turn, queues the setting forms and !cmd, refuses !rollback and /more" do
      lines = ["/models", "/models qwen", "/model", " /model ", "/model x", "/model clear", "/llm-context",
               "/llm-context strategy stale", "/thinking", "/thinking low", "/reasoning-history", "/reasoning-history all", "/guardrails", "/guardrails revoke 1", "/help", "/context", "!ls",
               "!rollback", "/more"]
      expect(lines.to_h { |line| [line, builtins.mid_turn(line)] }).to eq(
        "/models" => :anytime, "/models qwen" => :anytime, "/model" => :anytime, " /model " => :anytime,
        "/model x" => :queue, "/model clear" => :queue, "/llm-context" => :anytime,
        "/llm-context strategy stale" => :queue, "/thinking" => :anytime, "/thinking low" => :queue,
        "/reasoning-history" => :anytime, "/reasoning-history all" => :queue, "/guardrails" => :anytime, "/guardrails revoke 1" => :queue,
        "/help" => :anytime, "/context" => :anytime, "!ls" => :queue, "!rollback" => :refuse, "/more" => :refuse
      )
      expect(%w[/model /llm-context /thinking /guardrails].map { |line| builtins.anytime?(line) }).to all(be(false))
      expect(builtins.anytime?("/help")).to be(true)
      expect(builtins.listing.find { |item| item[:name] == "/model" }).to include(anytime: false, mid_turn: "depends")
      # It always runs mid-turn: not a line's own policy ("depends").
      expect(builtins.listing.find { |item| item[:name] == "/models" }).to include(anytime: true, mid_turn: "anytime")
    end

    it "offers the attached TUI's Tab list, its own commands among them" do
      expect(builtins.completions(:attached))
        .to eq(%w[/archive /bundle /callback /context /continue /cut /detach /driver /edits /exit /guardrails /help /llm-context /model /models /more /objectives /parent-answers /queue /quit /reasoning-history /recap /reload /running /stats /thinking /title /toolkit /unqueue
                  /working-set])
    end

    # The attached TUI dispatches its own commands on these ids.
    it "names the terminal's own commands by id, whatever the case, with --delete after an exit word" do
      ids = ["exit", "/exit", "/EXIT --DELETE", "/quit", "/quit --delete", "/archive", "/ARCHIVE", "/detach", "/Detach",
             "/stats", "/stats now", "/recap"].map { |line| builtins.lookup_local(line)&.id }
      expect(ids).to eq(%i[exit exit exit exit exit archive archive detach detach stats stats recap])
      expect(["quit", "exit now", "/exit --force", "/archive now", "/model", "no exit"].map { |line| builtins.lookup_local(line) })
        .to all(be_nil)
      expect(builtins.lookup("/exit")).to be_nil
      expect(["/exit --delete", "EXIT --DELETE", "/quit --delete"].map { |l| Samagotchi::SessionCommandCatalog.delete_on_exit?(l) }).to all(be(true))
      expect(Samagotchi::SessionCommandCatalog.delete_on_exit?("/exit")).to be(false)
    end

    it "is frozen, and each command #run runs has a handler" do
      expect(builtins).to be_frozen
      runnable = builtins.entries.reject(&:local)
      expect(runnable.map(&:id)).to eq(%i[rollback shell continue renamed_continue models guardrails context model llm_context thinking reasoning_history toolkit working_set edits parent_answers driver running reload bundle title objectives help callback recap_setting share participants])
      expect(runnable.map(&:handler)).to all(be_a(Proc))
    end
  end

  # Core's fallbacks (Entry#fallback: /share and /participants while the
  # participants bundle is absent): a bundle's command of the name takes
  # each place a name is checked or merged, and no list shows one.
  describe "a fallback" do
    let(:builtins) { Samagotchi::SessionCommandCatalog.register_builtins(described_class.new) }
    let(:words) { Samagotchi::SessionCommandCatalog::PARTICIPANTS_FALLBACK }

    it "is private, answers its words, and is in no list" do
      expect(builtins.private_command?("/share Alex")).to be(true)
      expect(builtins.fallback_words("/share Alex")).to eq(words)
      expect(builtins.fallback_words("/help")).to be_nil
      expect(builtins.listing.map { |item| item[:name] }).not_to include("/share", "/participants")
      expect(builtins.completions(:attached)).not_to include("/share", "/participants")
    end

    it "gives way to a bundle's command of its name; any other clash is refused as before" do
      entry = builtins.register("/share", "invite", source: "participants", private_command: true) { |_args| "ok" }

      expect(builtins.lookup("/share Alex")).to be(entry)
      expect(builtins.entries.count { |item| item.name == "/share" }).to eq(1)
      expect(builtins.fallback_words("/share")).to be_nil
      expect(builtins.listing.map { |item| item[:name] }).to include("/share")
      expect { builtins.register("/share", "again", source: "other") { |_args| nil } }.to raise_error(ArgumentError, /already registered/)
      expect { builtins.register("/participants", "core's again") { |_args| nil } }.to raise_error(ArgumentError, /already registered/)
    end

    it "gives way in .from_listing to a listed bundle's command, never a listed core one" do
      bundle = described_class.from_listing([{ name: "/share", source: "participants", private: true }], base: builtins)
      expect(bundle.lookup("/share").source).to eq("participants")
      expect(bundle.completions(:attached)).to include("/share")
      expect(bundle.lookup("/participants").fallback).to eq(words)

      # An older worker lists core's own terminal-only /share: the fallback stays.
      older = described_class.from_listing([{ name: "/share", source: "core", local: true, uis: ["attached"] }], base: builtins)
      expect(older.lookup("/share").fallback).to eq(words)
      expect(older.completions(:attached)).not_to include("/share")
    end

    it "gives way in Plugin::Api#command, as the test kit's registries have it" do
      registries = Samagotchi::Plugin::Registries.new(commands: builtins)
      api = Samagotchi::Plugin::Api.new(bundle: "participants", label: "plugin.rb (bundle participants)", registries: registries)
      api.command("/participants", "list", private: true) { |_args, _ctx| "list" }
      expect { api.command("/help", "mine") { |_args, _ctx| nil } }.to raise_error(ArgumentError, /already registered \(core\)/)
      api.commit!

      expect(builtins.lookup("/participants").source).to eq("participants")
    end

    it "answers its words when run, with values too, and /help leaves it out" do
      engine = double("engine", effective_model_ref: "m")
      allow(engine).to receive(:running_command) { |_name, &block| block.call }
      commands = Samagotchi::SessionCommands.new(engine: engine, turn_flow: nil, default_model: nil, registry: builtins)

      [commands.run("/share Alex"), commands.run("/share", values: { "name" => "Alex" })].each do |result|
        expect([result.status, result.output]).to eq([:error, "/share: #{words}"])
      end
      expect(commands.help_listing).not_to include("/share", "/participants")
    end
  end
end
