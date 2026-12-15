# frozen_string_literal: true

require "stringio"
require "samagotchi/toolkit_report_command"
require "samagotchi/toolkit_suggest"

RSpec.describe Samagotchi::ToolkitReportCommand do
  let(:fixture_dir) { File.expand_path("fixtures/toolkit_report", __dir__) }
  let(:sessions_dir) { File.join(fixture_dir, "sessions") }
  let(:log) { Samagotchi::SystemOne::Log.new(dir: fixture_dir, file: "toolkit_suggestions.jsonl") }
  let(:stdout) { StringIO.new }
  let(:stderr) { StringIO.new }
  let(:now) { Time.utc(2026, 10, 27, 13) }

  def command(argv = ["report"], empty_log: false)
    described_class.new(argv, stdout: stdout, stderr: stderr, sessions_dir: sessions_dir,
                        log: empty_log ? double(records: []) : log, now: now)
  end

  # The empty report's suggestion settings: what the empty-branch hint reads.
  def stub_suggest(mode:, host:, kits: nil, default: nil)
    allow(Samagotchi::Config).to receive(:get).and_call_original
    allow(Samagotchi::Config).to receive(:get).with("session.retention_days").and_return(14)
    allow(Samagotchi::Config).to receive(:get).with("toolkit.suggest.mode").and_return(mode)
    allow(Samagotchi::Config).to receive(:get).with("system_one.host").and_return(host)
    allow(Samagotchi::Config).to receive(:get).with("toolkit.default").and_return(default)
    allow(Samagotchi::Toolkit).to receive(:config_kits).and_return(kits) if kits
  end

  it "grades the kit on mode would run against the tools used from that turn on, against narrower logged kits" do
    expect(command.run).to eq(Samagotchi::CLI::Exit::OK)
    out = stdout.string

    # M2: the window runs to the session's end, so turn 1's web misses turn 2's write too.
    expect(out).to include("11111111 turn 1: kit:web (p=0.91, would suggested) → web: short of a tool (write)")
    expect(out).to include("11111111 turn 2: kit:web (p=0.88, would suggested) → web: short of a tool (write)")
    expect(out).to include("call_tool→chi/write")
    # M1: wider only when a narrower logged kit would also cover; archived sessions count.
    expect(out).to include("22222222 turn 1: kit:wide (p=0.80, would suggested) → wide: wider than needed " \
                           "(shell would also cover)")
    # M3 + M4: a below-threshold pick grades the default; raw-prompt calls come from the tool_response.
    expect(out).to include("33333333 turn 1: kit:web (p=0.30, would below_threshold) → full: wider than needed " \
                           "(web would also cover)")
    expect(out).to include("  tools: read, call_tool→github/search_issues")
    expect(out).to include("  tools: read, chrome_screenshot")
    # A toolkit chosen since: only the asked turn. A tool the line doesn't log (no built-in or plugin
    # tool registered when the ask started, M6) is covered unless the kit removes it.
    expect(out).to include("44444444 turn 1: kit:web (p=0.90, would suggested) → web: covers " \
                           "(its turn only: the toolkit was chosen later)")
    # Unreadable calls are never covers or wider; a defer grades the default.
    expect(out).to include("55555555 turn 1: undecided (p=0.70, would defer) → full: ungradable (tool calls not readable)")
    expect(out).to include("kit | suggestions | covers | short of a tool | wider than needed | ungradable | would")
    expect(out).to include("full | 2 | 0 | 0 | 1 | 1 | below_threshold 1, defer 1")
    expect(out).to include("web | 3 | 1 | 2 | 0 | 0 | suggested 3")
    expect(stderr.string).to eq("")
  end

  it "grades a logged plugin tool (chi.tool) like a built-in: short on lean, chi/<name> too; covered on full and by add:" do
    report = described_class.new(["report"], sessions_dir: sessions_dir, log: log)
    rules = lambda do |name, **changes|
      Samagotchi::ToolkitSuggest.rules(Samagotchi::Toolkit.new(name: name, **changes).resolve(Samagotchi::Toolkit.kits))
    end
    entry = { "core_tools" => %w[read write delegate], "plugin_tools" => %w[web_search],
              "kits" => { "full" => rules.call("full"), "lean" => rules.call("lean"),
                          "search" => rules.call("lean", add: %w[web_search]) } }
    use = ->(name, group = nil) { described_class::ToolUse.new(name: name, group: group, label: name) }

    expect(report.send(:grade, entry, "lean", [use.call("read"), use.call("web_search")]))
      .to eq(["short of a tool", " (web_search)"])
    expect(report.send(:grade, entry, "lean", [use.call("web_search", "chi")])).to eq(["short of a tool", " (web_search)"])
    expect(report.send(:grade, entry, "search", [use.call("web_search")])).to eq(["covers", ""])
    expect(report.send(:grade, entry, "full", [use.call("web_search")]))
      .to eq(["wider than needed", " (search would also cover)"])
    # An older line logs no plugin tools: an unlogged name is covered unless removed, as before.
    expect(report.send(:grade, entry.except("plugin_tools"), "lean", [use.call("web_search")])).to eq(["covers", ""])
  end

  it "grades a :kit tool by a kit's adds only and an :always tool on every kit but one removing it" do
    report = described_class.new(["report"], sessions_dir: sessions_dir, log: log)
    rules = lambda do |name, **changes|
      Samagotchi::ToolkitSuggest.rules(Samagotchi::Toolkit.new(name: name, **changes).resolve(Samagotchi::Toolkit.kits))
    end
    entry = { "core_tools" => %w[read], "plugin_tools" => [], "always_tools" => %w[knowledge_search],
              "kit_tools" => %w[knowledge_add],
              "kits" => { "full" => rules.call("full"), "lean" => rules.call("lean"),
                          "quiet" => rules.call("lean", remove: %w[knowledge_search]),
                          "coord" => rules.call("lean", add: %w[knowledge_add]) } }
    use = ->(name, group = nil) { described_class::ToolUse.new(name: name, group: group, label: name) }

    expect(report.send(:grade, entry, "full", [use.call("knowledge_add")])).to eq(["short of a tool", " (knowledge_add)"])
    expect(report.send(:grade, entry, "lean", [use.call("knowledge_add", "chi")])).to eq(["short of a tool", " (knowledge_add)"])
    expect(report.send(:grade, entry, "coord", [use.call("knowledge_add")])).to eq(["covers", ""])
    expect(report.send(:grade, entry, "lean", [use.call("knowledge_search")]).first).to eq("covers")
    expect(report.send(:grade, entry, "quiet", [use.call("knowledge_search")])).to eq(["short of a tool", " (knowledge_search)"])
    # An older line (no kit_tools): graded as before.
    expect(report.send(:grade, entry.except("kit_tools"), "lean", [use.call("knowledge_add")]).first).to eq("covers")
  end

  it "never grades a raw-prompt call_tool whose target it can't read as covered" do
    report = described_class.new(["report"], sessions_dir: sessions_dir, log: log)
    message = { role: "tool_response", content: "[call_tool]\n{}", tool_ids: ["t1"] }

    expect(report.send(:joined_uses, message)).to eq([:ungradable])
  end

  it "grades an on-mode line by what the turn did, not what it would have done" do
    report = described_class.new(["report"], sessions_dir: sessions_dir, log: log)
    late = { "would" => "suggested", "did" => "timeout", "kit" => "web", "default_kit" => "full" }

    expect(report.send(:graded_kit, late)).to eq("full")
    expect(report.send(:graded_kit, late.merge("did" => "suggested"))).to eq("web")
  end

  it "caps days at retention and refuses a non-positive or malformed --days" do
    allow(Samagotchi::Config).to receive(:get).and_call_original
    allow(Samagotchi::Config).to receive(:get).with("session.retention_days").and_return(7)
    command(["report", "--days", "30"]).run
    expect(stdout.string).to include("last 7 days")

    stdout.truncate(0)
    expect(command(["report", "--days", "0"]).run).to eq(Samagotchi::CLI::Exit::USAGE)
    expect(stderr.string).to include("--days takes a positive whole number")
  end

  it "names the missing requirement on an empty report: toolkit.suggest.mode is off" do
    stub_suggest(mode: "off", host: "judge")

    expect(command(["report"], empty_log: true).run).to eq(Samagotchi::CLI::Exit::OK)
    expect(stdout.string).to eq("No toolkit suggestions in the last 14 days.\n" \
                                "toolkit.suggest.mode is off: nothing is asked (audit logs suggestions without changing a session)\n")
  end

  it "names the missing requirement on an empty report: no system_one.host" do
    stub_suggest(mode: "audit", host: nil)

    expect(command(["report"], empty_log: true).run).to eq(Samagotchi::CLI::Exit::OK)
    expect(stdout.string).to eq("No toolkit suggestions in the last 14 days.\n" \
                                "toolkit.suggest needs system_one.host: nothing is asked without it\n")
  end

  it "names the missing requirement on an empty report: fewer than 2 described config kits" do
    stub_suggest(mode: "audit", host: "judge", default: nil, kits: {
      "web" => { "base" => "lean", "description" => "browsing the web" },
      "plain" => { "base" => "lean" },
      "undecided" => { "base" => "lean", "description" => "defer" }
    })

    expect(command(["report"], empty_log: true).run).to eq(Samagotchi::CLI::Exit::OK)
    expect(stdout.string).to eq("No toolkit suggestions in the last 14 days.\n" \
                                "toolkit.suggest asks only when at least 2 kits besides the default (full) " \
                                "have a description: (1 in config.yml toolkit.kits; bundle and memory kits can add more)\n")
  end

  it "stays terse on an empty report when the ask can run (2 described config kits and a host)" do
    stub_suggest(mode: "audit", host: "judge", default: "lean", kits: {
      "web" => { "base" => "lean", "description" => "browsing the web" },
      "docs" => { "base" => "lean", "description" => "writing docs" },
      "plain" => { "base" => "lean" },
      "undecided" => { "base" => "lean", "description" => "defer" },
      "lean" => { "base" => "lean", "description" => "the default kit" }
    })

    expect(command(["report"], empty_log: true).run).to eq(Samagotchi::CLI::Exit::OK)
    expect(stdout.string).to eq("No toolkit suggestions in the last 14 days.\n")
  end

  it "includes the fixture's archived session when building the report set" do
    summaries = Samagotchi::Session.list(state_dir: sessions_dir, include_archived: true)
    expect(summaries.map(&:id)).to include("22222222-2222-4222-8222-222222222222")
    expect(summaries.find { |session| session.id.start_with?("2222") }.archived).to be(true)
  end

  describe "closed kits" do
    def rules_for(name, config_kits)
      Samagotchi::ToolkitSuggest.rules(Samagotchi::Toolkit.new(name: name).resolve(
        Samagotchi::Toolkit.kits(config: config_kits)
      ))
    end

    def use(name, group = nil) = described_class::ToolUse.new(name: name, group: group, label: name)

    it "logs closed and reaches_rest? only when true" do
      closed = rules_for("nano", { "nano" => { "tools" => %w[execute task_wait] } })
      expect(closed["closed"]).to be(true)
      expect(closed).not_to have_key("reaches_rest?")
      open = rules_for("lean", {})
      expect(open).not_to have_key("closed")
      expect(open).not_to have_key("reaches_rest?")
      lazy = rules_for("nano-lazy", { "nano-lazy" => { "tools" => %w[execute task_wait call_tool] } })
      expect(lazy["closed"]).to be(true)
      expect(lazy["reaches_rest?"]).to be(true)
    end

    it "grades a closed kit as missing the :always tool it doesn't list" do
      report = described_class.new(["report"], sessions_dir: sessions_dir, log: log)
      entry = { "core_tools" => %w[read], "plugin_tools" => [], "always_tools" => %w[knowledge_search],
                "kit_tools" => [],
                "kits" => { "nano" => rules_for("nano", { "nano" => { "tools" => %w[execute task_wait] } }) } }

      expect(report.send(:grade, entry, "nano", [use("knowledge_search")]).first).to eq("short of a tool")
      expect(report.send(:grade, entry, "nano", [use("read")]).first).to eq("short of a tool")

      entry = entry.merge("kits" => { "nano-always" => rules_for("nano-always",
                                                                 { "nano-always" => { "tools" => %w[execute knowledge_search] } }) })
      expect(report.send(:grade, entry, "nano-always", [use("knowledge_search")]).first).to eq("covers")
    end

    it "grades a strict closed kit as covering a layer tool it doesn't list" do
      report = described_class.new(["report"], sessions_dir: sessions_dir, log: log)
      entry = { "core_tools" => %w[read], "plugin_tools" => [], "always_tools" => [], "kit_tools" => [],
                "kits" => { "nano" => rules_for("nano", { "nano" => { "tools" => %w[execute task_wait] } }) } }

      expect(report.send(:grade, entry, "nano", [use("forget_outputs")]).first).to eq("covers")
    end

    it "grades a strict closed kit by its list: a used tool it declares covers, an unlogged one misses" do
      report = described_class.new(["report"], sessions_dir: sessions_dir, log: log)
      entry = { "core_tools" => %w[execute task_wait read], "plugin_tools" => [],
                "always_tools" => [], "kit_tools" => [],
                "kits" => { "nano" => rules_for("nano", { "nano" => { "tools" => %w[execute task_wait] } }) } }

      expect(report.send(:grade, entry, "nano", [use("execute"), use("task_wait")]).first).to eq("covers")
      expect(report.send(:grade, entry, "nano", [use("read")]).first).to eq("short of a tool")
    end

    it "grades a lazy closed kit as covering the rest" do
      report = described_class.new(["report"], sessions_dir: sessions_dir, log: log)
      entry = { "core_tools" => %w[read], "plugin_tools" => [],
                "always_tools" => [], "kit_tools" => [],
                "kits" => { "nano-lazy" => rules_for("nano-lazy", { "nano-lazy" => { "tools" => %w[execute task_wait call_tool] } }) } }

      expect(report.send(:grade, entry, "nano-lazy", [use("read")]).first).to eq("covers")
    end

    it "counts an older line as open" do
      report = described_class.new(["report"], sessions_dir: sessions_dir, log: log)
      old = { "all_core" => false, "core" => %w[read], "added" => [], "removed" => [], "groups" => [] }
      entry = { "core_tools" => %w[read], "plugin_tools" => [], "always_tools" => %w[knowledge_search],
                "kit_tools" => [], "kits" => { "lean" => old } }

      expect(report.send(:grade, entry, "lean", [use("knowledge_search")]).first).to eq("covers")
    end
  end
end
