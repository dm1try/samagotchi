# frozen_string_literal: true

require "json"
require "shellwords"
require "stringio"
require "tmpdir"
require "spec_helper"
require "samagotchi/page_command"
require_relative "support/bundle_pages"

# `chi page run | show | list | rm` (expect: pages_expect_spec): output and exit codes against a temp config
# and state dir. run starts a real runner process.
RSpec.describe Samagotchi::PageCommand do
  include BundlePages

  let(:tmp) { Dir.mktmpdir("page-command") }
  let(:pages) { Samagotchi::Pages }
  let(:store) { Samagotchi::Pages::Store }
  let(:fixtures) { File.expand_path("fixtures/pages", __dir__) }
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }

  around do |example|
    with_env("XDG_CONFIG_HOME" => File.join(tmp, "config"), "XDG_STATE_HOME" => File.join(tmp, "state")) { example.run }
  ensure
    FileUtils.rm_rf(tmp)
  end

  def run(*argv) = described_class.new(argv, stdout: out, stderr: err).run

  def script(name, body)
    FileUtils.mkdir_p(pages.scripts_dir)
    File.write(pages.user_script_path(name), body)
  end

  def usage_page
    FileUtils.mkdir_p(pages.scripts_dir)
    FileUtils.cp(File.join(fixtures, "usage.rb"), pages.script_path("usage"))
    FileUtils.cp(File.join(fixtures, "usage.json"), pages.scripts_dir)
  end

  it "prints its usage, and refuses an unknown subcommand, a format, a bad name or a stray argument" do
    expect(run).to eq(0)
    expect(out.string).to start_with("Usage: chi page <run|show|list|rm|expect>")
    expect(run("--help")).to eq(0)
    expect(run("run", "--help")).to eq(0)

    expect(run("open")).to eq(2)
    expect(run("run")).to eq(2)
    expect(run("run", "a", "b")).to eq(2)
    expect(run("run", "Bad_Name")).to eq(2)
    expect(run("run", "usage", "--format", "yaml")).to eq(2)
    expect(run("list", "x")).to eq(2)
    expect(run("rm", "../x")).to eq(2)
    expect(err.string).to include("chi page: unknown subcommand open")
    expect(err.string).to include(%(chi page run: "Bad_Name" isn't a page name))
    expect(File.exist?(pages.state_dir)).to be(false)
  end

  it "says what to run when a bundle chi ships has the page but isn't installed" do
    expect(run("run", "schedules")).to eq(1)
    expect(err.string).to eq("chi page run: no page schedules: bundle schedules isn't installed: chi bundle install schedules\n")
  end

  it "names the pages folder the help's run line points at" do
    run("run", "--help")
    expect(out.string).to include("#{File.join(tmp, "config", "samagotchi", "pages")}/NAME.rb")

    with_env("XDG_CONFIG_HOME" => nil) do
      expect(run("run", "--help")).to eq(0)
      expect(out.string).to include("~/.config/samagotchi/pages/NAME.rb")
    end
  end

  describe "run" do
    it "prints the usage page's own numbers and total" do
      usage_page
      expect(run("run", "usage")).to eq(0)
      lines = out.string.lines.map(&:chomp)
      expect(lines[0]).to match(/\Apage usage: "Usage, last 7 days" \(\d+\.\d s\)\z/)
      expect(lines[1..]).to eq(["- text: Stored cost per model. 412 turns.",
                                "- table, 3 rows, columns: Model, Turns, Stored",
                                "    claude:sonnet-5-5 | 96 | $14.2210",
                                "    openrouter:deepseek-v4 | 141 | $3.9042",
                                "    splash:qwen3.8-flash-next | 175 | $0.0000",
                                "    total: Total | 412 | $18.1252"])
    end

    it "prints a text's first 3 lines, a dropped count, :count cells, nil as — and a walk" do
      script("mix", <<~RUBY)
        page "Mix" do |ui|
          ui.text "one\\ntwo\\nthree\\nfour"
          ui.table (1..502).map { |i| { "n" => i, "p" => i * 1500, "x" => nil } }, columns: %w[n p x], format: { "p" => :count }
          ui.walk title: "W", actors: %w[a b], steps: [{ id: 1, actor: "a", does: "x" }, { id: 2, actor: "b", sees: "y" }]
        end
      RUBY
      expect(run("run", "mix")).to eq(0)
      expect(out.string.lines.map(&:chomp)[1..]).to eq(["- text: one", "    two", "    three …",
                                                        "- table, 500 rows (2 dropped), columns: n, p, x",
                                                        "    1 | 1.5k | —", "    2 | 3k | —", "    3 | 4.5k | —",
                                                        '- walk: "W", 2 steps'])
    end

    it "fails naming the line, prints the script's stderr and says the good result is kept" do
      usage_page
      expect(run("run", "usage")).to eq(0)
      script("usage", "warn 'about to fail'\npage 'Usage' do |ui|\n  raise 'boom'\nend\n")

      expect(run("run", "usage")).to eq(1)
      lines = err.string.lines.map(&:chomp)
      expect(lines[0]).to eq("error: line 3: boom")
      expect(lines[1]).to eq("  about to fail")
      expect(lines[2]).to match(/\Athe result of \d{4}-\d\d-\d\d \d\d:\d\d is kept\z/)
      expect(store.read("usage").blocks.size).to eq(2)
    end

    it "prints the stored page as one JSON object" do
      usage_page
      expect(run("run", "usage", "--format", "json")).to eq(0)
      page = JSON.parse(out.string)
      expect(page.keys).to eq(%w[name title blocks ran_at duration_ms script_sha error params])
      expect(page["blocks"][1]["total"]).to eq(["Total", 412, 18.1252])
    end

    it "prints the stored page in full as lines: a line per text line and table row, == block N before each block" do
      script("mix", <<~RUBY)
        page "Mix" do |ui|
          ui.text "one\\ntwo\\nthree\\nfour"
          ui.table (1..502).map { |i| { "n" => i, "p" => i * 1500, "x" => i == 1 ? "a\\nb" : nil } }, columns: %w[n p x],
                   format: { "p" => :count }, total: { "n" => "all", "p" => 3000 }
          ui.walk title: "W", actors: %w[a b], steps: [{ id: 1, actor: "a", does: "x" }, { id: 2, actor: "b", sees: "y" }]
        end
      RUBY
      expect(run("run", "mix", "--format", "lines")).to eq(0)
      lines = out.string.lines.map(&:chomp)
      expect(lines[0..1]).to match([%(page mix: "Mix"), /\Aran_at: \d{4}-\d\d-\d\dT/])
      expect(lines[2..7]).to eq(["== block 1: text", "one", "two", "three", "four", "== block 2: table"])
      expect(lines[8..10]).to eq(["n | p | x", "1 | 1.5k | a b", "2 | 3k | —"])
      expect(lines[508]).to eq("500 | 750k | —")
      expect(lines[509..]).to eq(["total: all | 3k | —", "(2 rows dropped)", "== block 3: walk", "walk: W", "actors: a, b",
                                  "1 | a | does: x", "2 | b | sees: y"])
    end

    it "prints the kept page as lines after a failed run, with the failure, and exits 1" do
      usage_page
      expect(run("run", "usage")).to eq(0)
      script("usage", "page 'Usage' do |ui|\n  raise 'boom'\nend\n")
      out.truncate(0)
      out.rewind
      expect(run("run", "usage", "--format", "lines")).to eq(1)
      lines = out.string.lines.map(&:chomp)
      expect(lines[2]).to eq("error: line 2: boom")
      expect(lines[3..5]).to eq(["== block 1: text", "Stored cost per model. 412 turns.", "== block 2: table"])
      expect(lines.last).to eq("total: Total | 412 | $18.1252")
      expect(run("list", "--format", "lines")).to eq(2)
    end

    it "escapes a | and a \\ in a lines cell, so a cell stays one cell" do
      script("pipes", <<~'RUBY')
        page "Pipes" do |ui|
          ui.table [{ "a" => "grep x | head", "b" => 'C:\\dir | ok | ' }], columns: %w[a b]
          ui.walk title: "W", actors: %w[a b], steps: [{ id: 1, actor: "a", does: "x | y" }]
        end
      RUBY
      expect(run("run", "pipes", "--format", "lines")).to eq(0)
      lines = out.string.lines.map(&:chomp)
      expect(lines[4]).to eq('grep x \\| head | C:\\\\dir \\| ok \\| ')
      expect(lines[4].split(/(?<!\\) \| /).map { |c| c.gsub(/\\(.)/, '\\1') }).to eq(["grep x | head", 'C:\\dir | ok | '])
      expect(lines.last).to eq('1 | a | does: x \\| y')
    end

    it "puts a \\ before a block's line that starts like a block header" do
      script("forge", %(page "Forge" do |ui|\n  ui.text "a\\n== block 9: table\\nb"\n  ui.table [{ "x" => "== block 8: x" }], columns: %w[x]\nend\n))
      expect(run("run", "forge", "--format", "lines")).to eq(0)
      lines = out.string.lines.map(&:chomp)
      expect(lines[2..]).to eq(["== block 1: text", "a", "\\== block 9: table", "b", "== block 2: table", "x", "\\== block 8: x"])
    end

    it "prints the failed run's stderr tail after the error as lines" do
      script("loud", "page 'Loud' do |ui|\n  warn 'first'\n  warn 'second'\n  raise 'boom'\nend\n")
      expect(run("run", "loud", "--format", "lines")).to eq(1)
      lines = out.string.lines.map(&:chomp)
      expect(lines[2]).to eq("error: line 4: boom")
      expect(lines[3..4]).to eq(["  first", "  second"])
    end

    it "runs the page with the folder it was typed in as the launch folder" do
      out_file = File.join(tmp, "launch_dir.txt")
      script("from", "File.write(#{out_file.inspect}, ENV[#{Samagotchi::Pages::LAUNCH_DIR_KEY.inspect}].to_s)\npage('From') { }\n")
      folder = File.join(tmp, "work").tap { |dir| FileUtils.mkdir_p(dir) }
      Dir.chdir(folder) { expect(run("run", "from")).to eq(0) }
      expect(File.realpath(File.read(out_file))).to eq(File.realpath(folder))
    end

    it "runs the page with no launch folder when the folder it was typed in is gone" do
      out_file = File.join(tmp, "launch_dir.txt")
      script("from", "File.write(#{out_file.inspect}, ENV.key?(#{Samagotchi::Pages::LAUNCH_DIR_KEY.inspect}).to_s)\npage('From') { }\n")
      allow(Dir).to receive(:pwd).and_raise(Errno::ENOENT)
      expect(run("run", "from")).to eq(0)
      expect(File.read(out_file)).to eq("false")
    end

    it "exits 1 for an unknown page and for one already running" do
      expect(run("run", "nope")).to eq(1)
      expect(err.string).to include("chi page run: no page nope")

      script("usage", "page('Usage') { }\n")
      store.locked("usage") { expect(run("run", "usage")).to eq(1) }
      expect(err.string).to include("chi page run: page usage is already running")
    end

    it "runs a page with a name=value param, stores the value and prints the params line" do
      script("periods", <<~'RUBY')
        days = param "days", { "7" => "7 days", "14" => "14 days", "30" => "30 days" }, label: "Period"
        page "Periods" do |ui|
          ui.text "days=#{days}"
        end
      RUBY
      expect(run("run", "periods", "days=30")).to eq(0)
      lines = out.string.lines.map(&:chomp)
      expect(lines[0]).to match(/\Apage periods: "Periods" \(\d+\.\d s\)\z/)
      expect(lines[1]).to eq("params: days=30 (7, 14, 30)")
      expect(lines[2]).to eq("- text: days=30")
      expect(store.read("periods").params.first["value"]).to eq("30")
    end

    it "runs a page with no value, which takes the first choice, and prints it" do
      script("periods", <<~'RUBY')
        days = param "days", %w[7 14 30], label: "Period"
        page "Periods" do |ui|
          ui.text "days=#{days}"
        end
      RUBY
      expect(run("run", "periods")).to eq(0)
      expect(out.string.lines.map(&:chomp)[1]).to eq("params: days=7 (7, 14, 30)")
    end

    it "fails a bad param value with no script line: the mistake is in the run's values" do
      script("periods", <<~'RUBY')
        days = param "days", %w[7 14 30], label: "Period"
        page "Periods" do |ui|
          ui.text "days=#{days}"
        end
      RUBY
      expect(run("run", "periods", "days=90")).to eq(1)
      expect(err.string.lines.map(&:chomp)).to eq(['error: param days is "90" (use 7, 14 or 30)'])
    end

    it "joins two params on the params line" do
      script("two", <<~'RUBY')
        days = param "days", %w[7 14 30]
        group = param "group", { "model" => "model", "project" => "project" }
        page "Two" do |ui|
          ui.text "#{days} #{group}"
        end
      RUBY
      expect(run("run", "two", "days=30", "group=project")).to eq(0)
      expect(out.string.lines.map(&:chomp)[1]).to eq("params: days=30 (7, 14, 30), group=project (model, project)")
    end

    it "refuses a param argument that isn't name=value, or a repeated name, exit 2" do
      script("periods", "page('Periods') { |ui| ui.text 'x' }\n")
      expect(run("run", "periods", "days")).to eq(2)
      expect(run("run", "periods", "=30")).to eq(2)
      expect(run("run", "periods", "Days=30")).to eq(2)
      expect(run("run", "periods", "days=")).to eq(2)
      expect(run("run", "periods", "days=7", "days=14")).to eq(2)
      expect(err.string).to include("isn't name=value")
      expect(err.string).to include("param days is given twice")
      expect(store.read("periods").state).to eq(:never_ran)
    end

    it "prints the params line in --format lines after ran_at" do
      script("periods", <<~'RUBY')
        days = param "days", { "7" => "7 days", "30" => "30 days" }, label: "Period"
        page "Periods" do |ui|
          ui.text "days=#{days}"
        end
      RUBY
      expect(run("run", "periods", "days=30", "--format", "lines")).to eq(0)
      lines = out.string.lines.map(&:chomp)
      expect(lines[1]).to match(/\Aran_at: /)
      expect(lines[2]).to eq("params: days=30 (7, 30)")
      expect(lines[3]).to eq("== block 1: text")
    end

    it "carries the params in --format json" do
      script("periods", <<~'RUBY')
        days = param "days", %w[7 30], label: "Period"
        page "Periods" do |ui|
          ui.text "days=#{days}"
        end
      RUBY
      expect(run("run", "periods", "days=30", "--format", "json")).to eq(0)
      expect(JSON.parse(out.string)["params"]).to eq([{ "name" => "days", "label" => "Period", "value" => "30",
                                                        "choices" => [{ "value" => "7", "label" => "7" },
                                                                      { "value" => "30", "label" => "30" }] }])
    end
  end

  describe "show" do
    # The page of docs/pages.md's example, with a second param.
    def demo_page
      script("demo", <<~'RUBY')
        days = param "days", { "7" => "7 days", "14" => "14 days", "30" => "30 days" }, label: "Period"
        param "group", { "model" => "By model", "project" => "By project" }, label: "Group by"
        page "Usage, last #{days} days" do |ui|
          ui.text "Stored cost per **model**.\n\nAll projects."
          ui.table [{ name: "claude:sonnet-5-5", turns: 411, cost: 14.221, note: "grep x | head" },
                    { name: "openrouter:deepseek-v4", turns: 604, cost: 3.9042, note: nil },
                    { name: "splash:glimmer-1.5", turns: 1750, cost: nil, note: "local" }],
                   columns: { name: "Name", turns: "Turns", cost: "Stored", note: "Note" },
                   format: { turns: :count, cost: :money }, total: { name: "Total", turns: 2765, cost: 18.1252 }
          ui.walk title: "Release", actors: %w[developer CI],
                  steps: [{ id: "s1", actor: "developer", does: "tags" }, { id: "s2", actor: "CI", does: "publishes" }]
        end
      RUBY
    end

    # What +argv+ prints, alone; its exit code is checked.
    def shown(*argv, exit_code: 0)
      out.truncate(0)
      out.rewind
      expect(run("show", *argv)).to eq(exit_code)
      out.string.lines.map(&:chomp)
    end

    let(:table_node) do
      ["2 table  3 rows, 4 columns, total",
       '         columns: name "Name" | turns "Turns" :count (key) | cost "Stored" :money (key) | note "Note"']
    end

    it "prints the stored page as a tree: the choices with the pressed one, a node per block, the line that runs it" do
      demo_page
      expect(run("run", "demo", "days=30")).to eq(0)
      ran_at = store.read("demo").ran_at
      expect(shown("demo")).to eq(['page demo: "Usage, last 30 days"', "ran_at: #{ran_at}",
                                   'param days = 30   Period: 7 "7 days" | 14 "14 days" | [30 "30 days"]',
                                   'param group = model   Group by: [model "By model"] | project "By project"',
                                   '1 text   3 lines: "Stored cost per **model**."', *table_node,
                                   '3 walk   "Release": 2 steps, actors: developer, CI',
                                   "run:  chi page run demo days=30 group=model", "open: chi page show demo N"])
      expect(shown("demo", "--format", "text")).to eq(shown("demo"))
    end

    it "opens a block in full under its node" do
      demo_page
      run("run", "demo")
      expect(shown("demo", "2")).to eq(['page demo: "Usage, last 7 days"', "ran_at: #{store.read("demo").ran_at}", *table_node,
                                        "Name | Turns | Stored | Note", 'claude:sonnet-5-5 | 411 | $14.2210 | grep x \\| head',
                                        "openrouter:deepseek-v4 | 604 | $3.9042 | —", "splash:glimmer-1.5 | 1.8k | — | local",
                                        "total: Total | 2.8k | $18.1252 | —"])
    end

    it "prints in json and lines what run printed" do
      demo_page
      %w[json lines].each do |format|
        out.truncate(0)
        out.rewind
        expect(run("run", "demo", "--format", format)).to eq(0)
        printed = out.string.lines.map(&:chomp)
        expect(shown("demo", "--format", format)).to eq(printed)
      end
    end

    it "shows a page that never ran, exit 0" do
      script("draft", "page('Draft') { }\n")
      expect(shown("draft")).to eq(['page draft: ""', "ran_at: never", "run:  chi page run draft"])
      expect(shown("draft", "1", exit_code: 1)).to eq([])
      expect(err.string).to eq("chi page show: page draft has no blocks\n")
    end

    it "shows the kept result of a page whose last run failed, and that its script changed, exit 0" do
      script("failing", "page('Fails later') { |ui| ui.text 'first good run' }\n")
      run("run", "failing")
      script("failing", "page('Fails later') do |ui|\n  ui.text 'x'\n  raise 'no data today'\nend\n")
      expect(run("run", "failing")).to eq(1)
      head = ['page failing: "Fails later"', "ran_at: #{store.read("failing").ran_at}", "error: line 3: no data today"]
      expect(shown("failing")).to eq([*head, "changed: the script changed since this result was made",
                                      '1 text   1 line: "first good run"', "run:  chi page run failing", "open: chi page show failing N"])
      expect(shown("failing", "1")).to eq([*head, '1 text   1 line: "first good run"', "first good run"])
    end

    it "exits 1 for no such page and for a block past the end" do
      script("one", "page('One') { |ui| ui.text 'x' }\n")
      run("run", "one")
      demo_page
      run("run", "demo")
      expect(shown("nope", exit_code: 1)).to eq([])
      expect(shown("one", "2", exit_code: 1)).to eq([])
      expect(shown("demo", "7", exit_code: 1)).to eq([])
      expect(err.string.lines.map(&:chomp)).to eq(["chi page show: no page nope", "chi page show: page one has 1 block (no block 2)",
                                                   "chi page show: page demo has 3 blocks (no block 7)"])
    end

    it "refuses no NAME, a third word, a number that isn't one, and N with json or lines, exit 2" do
      shown(exit_code: 2)
      shown("demo", "1", "2", exit_code: 2)
      shown("demo", "0", exit_code: 2)
      shown("demo", "two", exit_code: 2)
      shown("Bad_Name", exit_code: 2)
      shown("demo", "--format", "yaml", exit_code: 2)
      %w[json lines].each { |format| shown("demo", "1", "--format", format, exit_code: 2) }
      hint = " (see chi page show --help)"
      expect(err.string.lines.map(&:chomp).values_at(0..3, 5..)).to eq(
        ["chi page show: give the page's NAME#{hint}",
         "chi page show: show takes NAME and a block number (unexpected 2)#{hint}",
         "chi page show: show takes NAME and a block number (unexpected 0)#{hint}",
         "chi page show: show takes NAME and a block number (unexpected two)#{hint}",
         %(chi page show: unknown format "yaml": use --format text|json|lines#{hint}),
         "chi page show: a block number goes with the tree: leave --format out#{hint}",
         "chi page show: a block number goes with the tree: leave --format out#{hint}"]
      )
    end

    it "writes nothing, and answers while the page is running" do
      demo_page
      run("run", "demo")
      seen = -> { [store.file_id("demo"), File.mtime(store.output_path("demo")), Dir.children(pages.state_dir).sort] }
      before = seen.call
      store.locked("demo") do
        expect(run("run", "demo")).to eq(1)
        expect(shown("demo").first).to eq('page demo: "Usage, last 7 days"')
        shown("demo", "1")
        shown("demo", "--format", "json")
      end
      expect(seen.call).to eq(before)
    end

    it "prints a run line a shell reads back as the same choice" do
      script("weeks", <<~RUBY)
        param "days", ["this week", "last week", "x; echo $HOME"]
        page("Weeks") { |ui| ui.text "x" }
      RUBY
      ["last week", "x; echo $HOME"].each do |value|
        expect(run("run", "weeks", "days=#{value}")).to eq(0)
        line = shown("weeks").find { |l| l.start_with?("run:") }
        expect(line.delete_prefix("run:  ").shellsplit).to eq(["chi", "page", "run", "weeks", "days=#{value}"])
      end
    end
  end

  describe "list" do
    it "lists each page's title and state, and changed" do
      usage_page
      run("run", "usage")
      script("broken", "page('Broken') do |ui|\n  raise 'no'\nend\n")
      run("run", "broken")
      script("draft", "page('Draft') { }\n")
      File.write(pages.script_path("usage"), "#{File.read(pages.script_path("usage"))}\n# edited\n")
      out.truncate(0)
      out.rewind

      expect(run("list")).to eq(0)
      expect(out.string.lines.map(&:rstrip).map { |line| line.sub(/\d+ s ago/, "N s ago") })
        .to eq(["broken                      failed N s ago (line 2)",
                "draft   (never ran)",
                "usage   Usage, last 7 days  ran N s ago, changed"])
    end

    it "keeps a title with a newline or a tab on its row" do
      script("multi", "page(\"Two\\nlines\\tand a tab\") { }\n")
      expect(run("run", "multi")).to eq(0)
      out.truncate(0)
      out.rewind

      expect(run("list")).to eq(0)
      expect(out.string.lines.size).to eq(1)
      expect(out.string).to match(/\Amulti  Two lines and a tab  ran \d+ s ago\n\z/)
    end

    it "lists as JSON without the blocks" do
      script("draft", "page('Draft') { }\n")
      expect(run("list", "--format", "json")).to eq(0)
      expect(JSON.parse(out.string)).to eq([{ "name" => "draft", "title" => nil, "ran_at" => nil, "duration_ms" => nil,
                                              "script_sha" => nil, "error" => nil, "params" => [], "state" => "never_ran",
                                              "changed" => false, "bundle" => nil, "script" => pages.script_path("draft") }])
    end

    it "says there are none" do
      expect(run("list")).to eq(0)
      expect(out.string).to start_with("no pages")
    end
  end

  describe "rm" do
    it "removes a page in one line; an unknown one exits 1" do
      script("draft", "page('Draft') { }\n")
      expect(run("rm", "draft")).to eq(0)
      expect(out.string).to eq("removed page draft\n")
      expect(File.exist?(pages.script_path("draft"))).to be(false)

      expect(run("rm", "draft")).to eq(1)
      expect(err.string).to eq("chi page rm: no page draft\n")
    end

    it "refuses a bundle's page, exit 1, naming the way out; list names its bundle and script" do
      scripts = install_page_bundle
      expect(run("rm", "board")).to eq(1)
      expect(err.string).to eq("chi page rm: page board comes with the pager bundle: uninstall the bundle or write your own " \
                               "#{Samagotchi::Paths.tilde(pages.user_script_path("board"))}\n")
      expect(File.file?(File.join(scripts, "board.rb"))).to be(true)

      expect(run("list")).to eq(0)
      expect(out.string).to eq("board  (never ran)  pager bundle\n")
      out.truncate(0)
      out.rewind
      expect(run("list", "--format", "json")).to eq(0)
      expect(JSON.parse(out.string).first).to include("name" => "board", "bundle" => "pager", "script" => File.join(scripts, "board.rb"))
    end
  end
end
