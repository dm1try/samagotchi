# frozen_string_literal: true

require "json"
require "spec_helper"
require "samagotchi/pages"

# A stored page as text (Pages::TextForm): the words `chi page` prints.
RSpec.describe Samagotchi::Pages::TextForm do
  describe ".cell" do
    it "formats money, counts and nil as the page will" do
      expect(described_class.cell(14.221, "money")).to eq("$14.2210")
      expect(described_class.cell(999, "count")).to eq("999")
      expect(described_class.cell(1234, "count")).to eq("1.2k")
      expect(described_class.cell(3_400_000, "count")).to eq("3.4M")
      expect(described_class.cell(nil, "money")).to eq("—")
      expect(described_class.cell("n/a", "money")).to eq("n/a")
    end

    # The cases chi web prints the same (spec/web/public/page_table.test.js).
    JSON.parse(File.read(File.expand_path("fixtures/page_cell_cases.json", __dir__)))["cases"].each do |example|
      it "prints #{example["value"].inspect} (#{example["format"] || "no format"}) as #{example["text"]}, as chi web does" do
        expect(described_class.cell(example["value"], example["format"])).to eq(example["text"])
      end
    end

    it "prints a negative zero as 0, and a number with no whole value as it is" do
      expect(described_class.cell(-0.0, nil)).to eq("0")
      expect(described_class.cell(-0.0, "money")).to eq("$0.0000")
      expect(described_class.cell(1234.5, nil)).to eq("1234.5")
    end
  end

  it "says a block's type is one this chi doesn't print, in the summary and in the lines" do
    block = { "type" => "list", "items" => [] }
    expect(described_class.summary(block)).to eq(["- list (this chi doesn't print it)"])
    expect(described_class.block_lines(block)).to eq(["(a list block this chi doesn't print)"])
  end

  describe "a walk's lines" do
    def walk(title, actors, steps)
      result = Samagotchi::InlineWidgets.check("walk", { title: title, actors: actors, steps: steps })
      expect(result.error).to be_nil
      described_class.block_lines({ "type" => "walk", "data" => result.data })
    end

    it "print the actors and each step's fields by name, only those it has" do
      expect(walk("Save a form", %w[user server],
                  [{ id: "s1", actor: "user", does: "presses Save" }, { id: "s2", actor: "user", sees: "the saved form", next: "end" },
                   { id: "s3", actor: "server", does: "stores it", behind: "writes the row" }]))
        .to eq(["walk: Save a form", "actors: user, server", "s1 | user | does: presses Save",
                "s2 | user | sees: the saved form | next: end", "s3 | server | does: stores it | behind: writes the row"])
    end

    it "print a step's cases last" do
      cases = [{ when: "red", goto: "s1" }, { when: "a | b", goto: "s1" }]
      expect(walk("Release", %w[dev CI], [{ id: "s1", actor: "dev", does: "tags" },
                                          { id: "s2", actor: "CI", does: "publishes", sees: "the gem", cases: cases }]).last)
        .to eq('s2 | CI | does: publishes | sees: the gem | cases: when red goto s1; when a \\| b goto s1')
    end

    it "print a step that isn't a mapping as its text" do
      expect(described_class.block_lines({ "type" => "walk", "data" => { "title" => "W", "actors" => ["a"], "steps" => ["x"] } }))
        .to eq(["walk: W", "actors: a", "x"])
    end
  end

  describe ".node" do
    it "says a text's line count and its first line that isn't blank, cut" do
      node = ->(text) { described_class.node({ "type" => "text", "text" => text }, 1) }
      expect(node.call("\n  \none\ttwo\nthree")).to eq(['1 text   4 lines: "one two"'])
      expect(node.call("one")).to eq(['1 text   1 line: "one"'])
      expect(node.call("")).to eq(['1 text   0 lines: ""'])
      expect(node.call("a" * 60)).to eq([%(1 text   1 line: "#{"a" * 60}")])
      expect(node.call("a" * 61)).to eq([%(1 text   1 line: "#{"a" * 59}…")])
    end

    it "says a table's size, total and dropped rows, and its columns, a key that isn't a plain word quoted" do
      block = { "type" => "table", "rows" => [[1, 2]], "total" => [1, 2], "dropped" => 3,
                "columns" => [{ "key" => "a.b-c_1", "label" => "A" },
                              { "key" => "the cost", "label" => 'In "$"', "format" => "money", "key_column" => true }] }
      expect(described_class.node(block, 2)).to eq(["2 table  1 rows, 2 columns, total, 3 dropped",
                                                    '         columns: a.b-c_1 "A" | "the cost" "In \\"$\\"" :money (key)'])
      expect(described_class.node(block.except("total", "dropped"), 2).first).to eq("2 table  1 rows, 2 columns")
    end

    it "says a walk's title, steps and actors" do
      block = { "type" => "walk", "data" => { "title" => "W", "actors" => %w[a b], "steps" => [{}, {}] } }
      expect(described_class.node(block, 3)).to eq(['3 walk   "W": 2 steps, actors: a, b'])
    end

    it "says a type this chi doesn't print" do
      expect(described_class.node({ "type" => "list" }, 4)).to eq(["4 list   (a list block this chi doesn't print)"])
    end
  end

  describe ".tree" do
    def page(params)
      Samagotchi::Pages::Stored.new(name: "demo", title: "Demo", blocks: [], ran_at: "2026-12-25T01:25:01Z", duration_ms: 1,
                                    script_sha: "a", error: nil, current_sha: "a", params: params)
    end

    def param(value, *choices)
      { "name" => "days", "label" => "Period", "value" => value, "choices" => choices.map { |v, l| { "value" => v, "label" => l } } }
    end

    it "prints a choice whose label is its value once, and a value in the run line as a shell takes it" do
      expect(described_class.tree(page([param("last week", %w[7 7], ["last week", "last week"], ["30", "30 days"])])))
        .to eq(['page demo: "Demo"', "ran_at: 2026-12-25T01:25:01Z",
                'param days = last week   Period: 7 | [last week] | 30 "30 days"', "run:  chi page run demo days=last\\ week"])
      expect(described_class.tree(page([param("x; rm -rf ~", ["x; rm -rf ~", "x"])])).last)
        .to eq("run:  chi page run demo days=x\\;\\ rm\\ -rf\\ \\~")
    end

    it "keeps a value with a line break on its line" do
      lines = described_class.tree(page([param("a\nrun:  chi page rm demo", ["a\nrun:  chi page rm demo", "x\ny"])]))
      expect(lines.size).to eq(4)
      expect(lines.join).not_to match(/[[:cntrl:]]/)
    end
  end
end
