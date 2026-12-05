# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"
require "tmpdir"
require "samagotchi/bundle_manifest"
require "samagotchi/pages"
require "samagotchi/pages/builder"
require "samagotchi/pages/runner"
require "samagotchi/page_command"
require "samagotchi/sessions_command"
require "samagotchi/schedule_command"
require "samagotchi/session_metrics"

# The system bundle's pages skill (lib/samagotchi/bundles/system/skill_pages.md)
# against the code it teaches: its worked example runs through the builder,
# every command and call it names exists, and every limit it states is the
# constant's. The skill can't drift from Pages without one of these failing.
RSpec.describe "The pages skill" do
  # Lets, not constants: a constant assigned in a describe block lands on
  # Object, where inline-widgets' spec assigns one of the same name.
  let(:dir) { File.expand_path("../lib/samagotchi/bundles/system", __dir__) }
  let(:text) { File.read(File.join(dir, "skill_pages.md")) }
  let(:example) { text.scan(/^```ruby\n(.*?)^```$/m).map(&:first) }

  # The sessions `chi sessions list --scope=all --format json` gives the
  # example in place of the real command.
  let(:sessions) do
    [{ "id" => "a", "project" => "/p/alpha", "updated_at" => "2026-11-22T10:00:00.000+01:00" },
     { "id" => "b", "project" => "/p/beta", "updated_at" => "2026-11-22T09:00:00.000+01:00" },
     { "id" => "c", "project" => "/p/alpha", "updated_at" => "2026-11-20T09:00:00.000+01:00" }]
  end

  # The example loaded as the runner loads a script (Kernel#load with the
  # Collector's DSL as its wrap), Open3.capture2 standing in for the command.
  def run_example(code, success: true)
    status = instance_double(Process::Status, success?: success, exitstatus: success ? 0 : 1)
    allow(Open3).to receive(:capture2).with("chi", "sessions", "list", "--scope=all", "--format", "json")
                                      .and_return([JSON.generate(sessions), status])
    collector = Samagotchi::Pages::Runner::Collector.new
    Dir.mktmpdir("pages-skill") do |dir|
      path = File.join(dir, "example.rb")
      File.write(path, code)
      load(path, collector.dsl)
    end
    collector.builder.data
  end

  def subcommand_usage(usage, subcommand)
    lines = usage.lines
    index = lines.index { |line| line.match?(/\A\s+#{Regexp.escape(subcommand)}\b/) }
    return "" unless index

    indentation = lines[index].index(/\S/)
    lines.drop(index).take_while.with_index do |line, offset|
      offset.zero? || line.strip.empty? || line.index(/\S/).to_i > indentation
    end.join
  end

  def expect_subcommand_flags(usage, flags, subcommands, subcommand, expected)
    expect(subcommands).to include(subcommand)
    section = subcommand_usage(usage, subcommand)
    expect(section).not_to be_empty
    expected.each do |flag|
      name = flag.split("=").first
      expect(section).to include(flag)
      expect(flags.fetch(subcommand).names.flatten).to include(name)
    end
  end

  it "starts as a skill does and has its index line in the manifest, under 200 characters" do
    expect(text).to start_with("# Skill: pages\n")
    description = Samagotchi::BundleManifest.read(dir: dir).file_descriptions["skill_pages.md"]
    expect(description).to include("chi page run", "#/p/NAME")
    expect(description.length).to be < 200
  end

  it "has exactly one ruby example, and it builds through the page DSL the blocks the text says" do
    expect(example.size).to eq(1)
    data = run_example(example.first)
    expect(data["title"]).to eq("Sessions per day")
    expect(data["blocks"].map { |block| block["type"] }).to eq(%w[text table])
    expect(data["blocks"][0]["text"]).to eq("3 sessions on 2 days.")
    table = data["blocks"][1]
    expect(table["columns"].map { |c| c["key"] }).to eq(%w[day sessions projects])
    expect(table["columns"].find { |c| c["key"] == "sessions" }).to include("format" => "count", "key_column" => true)
    expect(table["rows"]).to eq([["2026-11-22", 2, 2], ["2026-11-20", 1, 1]])
    expect(table["total"]).to eq(["Total", 3, nil])
  end

  it "has its example raise a plain message when the command fails" do
    expect { run_example(example.first, success: false) }
      .to raise_error(RuntimeError, "chi sessions list --scope=all --format json failed (exit 1)")
  end

  it "names only chi page subcommands and flags that exist" do
    commands = text.scan(/`chi page ([^`]+)`/).map(&:first)
    expect(commands).not_to be_empty
    commands.each do |line|
      sub, *rest = line.split
      expect(Samagotchi::PageCommand::SUBCOMMANDS).to include(sub), line
      flags = rest.select { |word| word.start_with?("--") }
      flags.each { |flag| expect(Samagotchi::PageCommand::USAGE).to include("#{sub} ").and include(flag) }
    end
    expect(commands.map { |line| line.split.first }.uniq).to match_array(Samagotchi::PageCommand::SUBCOMMANDS)
  end

  it "pins data commands and analytics fields to their actual interfaces" do
    expect(text).to include("chi sessions list --scope=all --format json", "chi sessions stats ID --format json",
                            "chi schedule list --all --format json", "`chi self`")
    expect_subcommand_flags(Samagotchi::SessionsCommand::USAGE, Samagotchi::SessionsCommand::FLAGS,
                            Samagotchi::SessionsCommand::SUBCOMMANDS, "list", %w[--scope=all --format])
    expect_subcommand_flags(Samagotchi::SessionsCommand::USAGE, Samagotchi::SessionsCommand::FLAGS,
                            Samagotchi::SessionsCommand::SUBCOMMANDS, "stats", %w[--format])
    expect_subcommand_flags(Samagotchi::ScheduleCommand::USAGE, Samagotchi::ScheduleCommand::FLAGS,
                            Samagotchi::ScheduleCommand::SUBCOMMANDS, "list", %w[--all --format])
    expect(text).to include("`turn_records`", "`completed_at`", "`model_ref`", "`cost`", "`cost_estimate`")
    expect(text).to include(Samagotchi::AnalyticsFile::NAME)

    metrics = Samagotchi::SessionMetrics.new(clock: -> { 0.0 }, wall_clock: -> { Time.utc(2026, 11, 23) })
    metrics.call(type: :turn_started, session_id: "skill", prompt: "p")
    metrics.call(type: :generation_started, iteration: 1, model_ref: "host:model",
                 price: { input: 2.0, cache_read: 0.5, cache_write: 2.0, output: 10.0 })
    metrics.call(type: :generation_chunk, iteration: 1,
                 payload: { "choices" => [], "usage" => { "prompt_tokens" => 1000,
                                                          "completion_tokens" => 40, "cost" => 0 } })
    metrics.call(type: :generation_completed, iteration: 1)
    metrics.call(type: :turn_completed)
    record = JSON.parse(JSON.generate(metrics.snapshot[:turn_records].last))
    expect(record.keys).to include("completed_at", "model_ref", "cost", "cost_estimate")
  end

  it "names runtime.schedules with members a Schedule has, its rows and warning, and the bundle by its name" do
    require "samagotchi/pages/runtime"
    line = text[/^- Schedules: .*?(?=^- |^\n)/m]
    expect(line).to include("`runtime.schedules`", "`ui.table runtime.schedules.rows, columns: …`", "`.warning`",
                            "`chi bundle install schedules`", "`script`")
    members = Samagotchi::Pages::Runtime::SCHEDULE_MEMBERS.map(&:to_s)
    runs = line[/runs: ([^)]*)\)/, 1].scan(/`([a-z_]+)`/).flatten
    expect(runs).to match_array(Samagotchi::Pages::Runtime::Run.members.map(&:to_s))
    expect(line.scan(/`([a-z_]+)`/).flatten - %w[script] - runs - members).to eq([])
    expect(Samagotchi::Pages::Runtime::ScheduleList.instance_methods).to include(:rows, :warning)
    shipped = File.expand_path("../lib/samagotchi/bundles/schedules/manifest.yml", __dir__)
    expect(YAML.load_file(shipped)).to include("name" => "schedules", "pages" => ["schedules.rb"])
  end

  it "runs chi self and pins the flags in its own help" do
    Dir.mktmpdir("pages-self") do |tmp|
      env = { "HOME" => tmp, "XDG_CONFIG_HOME" => File.join(tmp, "config"), "XDG_STATE_HOME" => File.join(tmp, "state") }
      output, status = Open3.capture2(env, RbConfig.ruby, File.expand_path("../bin/chi", __dir__), "self", "--help")
      expect(status).to be_success
      expect(output).to include("Usage: chi self", "--model")
    end
  end

  it "names only ui calls the builder has, with its keyword names" do
    calls = text.scan(/`ui\.(\w+)\(([^)]*)\)`/)
    expect(calls.map(&:first)).to match_array(%w[text table walk])
    builder = Samagotchi::Pages::Builder.instance_method(:table).parameters.map { |param| param.last.to_s }
    calls.to_h["table"].scan(/(\w+):/).flatten.each { |kw| expect(builder).to include(kw) }
    walk_keys = calls.to_h["walk"].scan(/(\w+):/).flatten
    expect(walk_keys).to eq(%w[title actors steps])
  end

  it "shows a walk step and actors the walk schema takes (actors as Strings, not Hashes)" do
    step = text[/each step like\s+`(\{[^`]+\})`/, 1]
    actors = text[/`actors:` a list of [^`]*`(\[[^`]+\])`/, 1]
    expect(step).not_to be_nil
    expect(actors).not_to be_nil
    # rubocop:disable-next Security/Eval -- the skill's own literals
    data = { title: "t", actors: eval(actors), steps: [eval(step)] }
    expect(data[:actors]).to all(be_a(String))
    result = Samagotchi::InlineWidgets.check("walk", data)
    expect(result.error).to be_nil
    expect(Samagotchi::InlineWidgets.check("walk", data.merge(actors: data[:actors].map { |a| { id: a } })).error)
      .to include("an actor must be text")
  end

  it "teaches the page link as a plain Markdown link, never a code span, with the pages pill always beside it" do
    expect(text).to include("[Title](#/p/NAME)", "the `pages` pill in chi web's top bar", "Never put the link in backticks")
    expect(text).not_to include("`[Title](#/p/NAME)`")
  end

  it "shows a param line that runs through the page DSL, with param's keyword, and the name=value run" do
    line = text[/`(days = param [^`]+)`/, 1]
    expect(line).not_to be_nil
    keywords = line.scan(/(\w+): /).flatten
    collector_keywords = Samagotchi::Pages::Runner::Collector.instance_method(:param).parameters
                                                                .select { |kind, _| kind == :key }.map { |_, name| name.to_s }
    expect(keywords).to eq(["label"])
    expect(collector_keywords).to include(*keywords)

    collector = Samagotchi::Pages::Runner::Collector.new(params: { "days" => "30" })
    Dir.mktmpdir("pages-skill") do |dir|
      path = File.join(dir, "param.rb")
      File.write(path, "#{line}\npage('T') { |ui| ui.text days }\n")
      load(path, collector.dsl)
    end
    expect(collector.builder.data["blocks"]).to eq([{ "type" => "text", "text" => "30" }])
    expect(collector.params.data.first).to include("name" => "days", "label" => "Period", "value" => "30")
    expect(text).to include("`chi page run NAME name=value`")
    expect(Samagotchi::PageCommand::USAGE).to include("run NAME [name=value …]")
  end

  it "states each param limit as its constant in Pages" do
    expect(text[/1 to (\d+) choices/, 1].to_i).to eq(Samagotchi::Pages::MAX_CHOICES)
    expect(text[/value and label at most (\d+)\s+characters/, 1].to_i).to eq(Samagotchi::Pages::MAX_CHOICE)
    expect(text[/at most (\d+) params a page/, 1].to_i).to eq(Samagotchi::Pages::MAX_PARAMS)
  end

  it "states each limit as its constant in Pages" do
    expect(text[/(\d+) rows \(the rest are dropped/, 1].to_i).to eq(Samagotchi::Pages::MAX_ROWS)
    expect(text[/(\d+) columns, /, 1].to_i).to eq(Samagotchi::Pages::MAX_COLUMNS)
    expect(text[/(\d+) blocks, /, 1].to_i).to eq(Samagotchi::Pages::MAX_BLOCKS)
    expect(text[/blocks, (\d+) s\./, 1].to_i).to eq(Samagotchi::Pages::TIMEOUT_SECONDS)
    expect(text[/its first (\d+) rows/, 1].to_i).to eq(Samagotchi::PageCommand::TABLE_ROWS)
    expect(text).to include(*Samagotchi::Pages::FORMATS.map { |f| "`:#{f}`" })
  end
end
