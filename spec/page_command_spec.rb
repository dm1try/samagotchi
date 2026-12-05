# frozen_string_literal: true

require "json"
require "stringio"
require "tmpdir"
require "spec_helper"
require "samagotchi/page_command"
require_relative "support/bundle_pages"

# `chi page run | list | rm`: output and exit codes against a temp config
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
    expect(out.string).to start_with("Usage: chi page <run|list|rm>")
    expect(run("--help")).to eq(0)
    expect(run("run", "--help")).to eq(0)

    expect(run("show")).to eq(2)
    expect(run("run")).to eq(2)
    expect(run("run", "a", "b")).to eq(2)
    expect(run("run", "Bad_Name")).to eq(2)
    expect(run("run", "usage", "--format", "yaml")).to eq(2)
    expect(run("list", "x")).to eq(2)
    expect(run("rm", "../x")).to eq(2)
    expect(err.string).to include("chi page: unknown subcommand show")
    expect(err.string).to include(%(chi page run: "Bad_Name" isn't a page name))
    expect(File.exist?(pages.state_dir)).to be(false)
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
      expect(lines[509..]).to eq(["total: all | 3k | —", "(2 rows dropped)", "== block 3: walk", "walk: W",
                                  "1 | a | x", "2 | b | y"])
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
      expect(lines.last).to eq('1 | a | x \\| y')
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

  describe ".cell" do
    it "formats money, counts and nil as the page will" do
      expect(described_class.cell(14.221, "money")).to eq("$14.2210")
      expect(described_class.cell(999, "count")).to eq("999")
      expect(described_class.cell(1234, "count")).to eq("1.2k")
      expect(described_class.cell(3_400_000, "count")).to eq("3.4M")
      expect(described_class.cell(nil, "money")).to eq("—")
      expect(described_class.cell("n/a", "money")).to eq("n/a")
    end
  end
end
