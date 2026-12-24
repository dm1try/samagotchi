# frozen_string_literal: true

require "samagotchi/testing/rspec"
require "samagotchi/memory_bundle/installer"

# The reflect bundle's skill as installed: a system memory with its index
# description. What it makes a model do is checked by live runs, not
# here; this pins the lines a change must not lose.
RSpec.describe "The reflect bundle's skill", :bundle do
  let(:shipped) { File.expand_path("..", __dir__) }
  let(:skill) { File.read(File.join(sandbox.memory_dir, "skill_reflect.md")) }

  before do
    Samagotchi::MemoryBundle::Installer.new(source: shipped, name: "reflect", scope: "system", strict: true).run
  end

  it "lands as a system memory with its index description" do
    index = File.read(File.join(sandbox.memory_dir, "index.md"))
    expect(index).to match(/^- \*\*skill_reflect\*\* · system · .* · from reflect — Nightly reflect: read this project's reflect page, pick at most 3 problems, verify each, suggest the exact change; never apply$/)
    expect(skill).to start_with("# Skill: reflect\n")
  end

  it "reads the page as lines, in the form `chi page run --format lines` prints, and only from the saved output" do
    expect(skill).to include("`chi page run reflect --format lines`", "`sleep 30; chi page run reflect --format lines`",
                             "Never run the page again to see the\n     rest", "ends with a `[cut: …]` line stopped early",
                             "`read on with start_line: M, end_line: …`, make the next read exactly that",
                             "`read it in parts`,\n     read the same `start_line` again with half as many lines", "does not count as read",
                             "with no\n   pipe, `head`, `tail` or redirect", "the carry note is no stand-in for the page", "`page reflect: \"Reflect: <project>\"`",
                             "`this project`", "In a cell `\\|` is a `|` and `\\\\` is a `\\`",
                             "A line starting\n     `\\== block ` is text")
    expect(skill).not_to include("/tmp", "ruby -")
  end

  it "verifies with the gate-voted calls only, suggests at most 3, ends with the ledger and never applies" do
    expect(skill).to include("`read PATH`, `memory_read NAME`", "`rg -n PATTERN PATH`, `ls -l PATH`",
                             "`git log -1 --format=%cI -- PATH`, `chi self`", "Never name a file, memory, key or path you have not read",
                             "Never pad to 3", "3 × 100 / Error %", "Nothing worth changing today", "at most 3 short `Dropped:` lines", "then the ledger", "`Ledger (open / applied / rejected):`",
                             "keep at most 10 lines", "(<date>, <count> then)", "no `cd`,\n   `cat`, `&&` or `|`", "**Never apply on your own.**")
  end
end
