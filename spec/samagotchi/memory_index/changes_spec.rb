# frozen_string_literal: true

require "samagotchi/memory_index/changes"
require "samagotchi/objectives"

RSpec.describe Samagotchi::MemoryIndex::Changes do
  let(:header) { "# Memory index\n\n" }
  let(:one) { "- **one** · project · 2026-12-01 · 10 — first" }
  let(:two) { "- **two** · project · 2026-12-02 · 20 — second" }

  def between(old, now, system: ["", ""])
    described_class.between(old: { "project" => old, "system" => system[0] }, now: { "project" => now, "system" => system[1] })
  end

  def list(*lines) = "#{header}#{lines.join("\n")}\n"

  it "finds a new, an edited and a removed memory" do
    edited = one.sub("10", "11")
    three = one.gsub("one", "three")
    changes = between(list(one, two), list(edited, three))
    expect(changes.counts).to eq(new: 1, edited: 1, removed: 1)
    expect(changes.count).to eq(3)
    expect(changes).to be_only_entries
    expect(changes).not_to be_empty
    expect(changes.text).to eq("Project memories:\nNew:\n#{three}\nEdited (the line now):\n#{edited}\nRemoved: two")
  end

  it "takes a changed description alone for an edit" do
    expect(between(list(one), list(one.sub("first", "other"))).counts).to eq(new: 0, edited: 1, removed: 0)
  end

  it "takes a name with a space, and a rename as one removed and one new" do
    changes = between(list(one), list(one.sub("one", "my notes")))
    expect(changes.counts).to eq(new: 1, edited: 0, removed: 1)
    expect(changes.text).to include("- **my notes** ·", "Removed: one")
  end

  it "keeps both lines of a memory listed twice" do
    changes = between(list(one), list(one, one.sub("first", "again")))
    expect(changes.counts).to eq(new: 0, edited: 1, removed: 0)
    expect(changes.text).to include("first", "again")
  end

  it "says when a line that names no memory changed" do
    expect(between(list(one), list(one).sub("# Memory index", "# My index"))).not_to be_only_entries
    expect(between("No memories stored yet.", list(one))).not_to be_only_entries
    expect(between(list(one), list(one, "---"))).not_to be_only_entries
    expect(between(list(one), list(one), system: [list, "#{list}a hint line\n"])).not_to be_only_entries
  end

  it "takes blank lines, line ends, a final newline and the order for no change" do
    ["#{header}#{one}\n#{two}", "#{header}\n\n#{one}\n\n#{two}\n", list(one, two).gsub("\n", "\r\n"), list(two, one)].each do |now|
      changes = between(list(one, two), now)
      expect(changes).to be_empty
      expect(changes).to be_only_entries
      expect(changes.text).to eq("")
      expect(changes.note_text).to eq("The memory list in your system prompt is current again. Earlier memory list notes are out of date.")
    end
  end

  it "says both scopes' changes, and leaves out a scope without any" do
    sys = "- **tool** · system · 2026-12-03 · 5"
    expect(between(list(one), list(one), system: [list, list(sys)]).text).to eq("System memories:\nNew:\n#{sys}")
    both = between(list(one), list, system: [list, list(sys)])
    expect(both.note_text).to eq(<<~TEXT.chomp)
      The memory list in your system prompt is from an earlier start of this session. Since then these memories changed. Earlier memory list notes are out of date.
      Project memories:
      Removed: one
      System memories:
      New:
      #{sys}
    TEXT
  end

  it "gives the same digest for the same changes, another for more, and the empty text's for none" do
    digest = between(list(one), list(one, two)).digest
    expect(digest).to match(/\A\h{12}\z/)
    expect(between(list(one), "#{list(one)}\n#{two}").digest).to eq(digest)
    expect(between(list(one), list(two)).digest).not_to eq(digest)
    expect(between(list(one), list(one)).digest).to eq(Samagotchi::PromptPart.digest_of(""))
  end

  it "is no outside news for the objectives" do
    expect(Samagotchi::Objectives.outside_note?(described_class::NOTE_SOURCE, nil)).to be(false)
  end
end
