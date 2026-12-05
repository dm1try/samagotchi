# frozen_string_literal: true

require_relative "../../script/affected_specs/map_picks"

# The spec map's verdicts and picks, on an in-memory tree with both sides of
# each change and a small map.
RSpec.describe AffectedSpecs::MapPicks do
  # A tree with a base: +files+ and +base+ are { path => text } (nil: the
  # side lacks the file); +sides+ is { path => { old:, new: } }.
  MapTree = Struct.new(:files, :base, :sides) do
    def spec_files = files.keys.select { |path| path.end_with?("_spec.rb") }
    def read(path) = files[path]
    def read_base(path) = base[path]
    def changed_sides(path) = sides.fetch(path, { old: [], new: [] })
  end

  WIDGET = <<~RUBY
    module Samagotchi
      # A widget.
      class Widget
        LIMIT = 3

        def spin
          1
        end

        def stop
          TEXT
        end

        TEXT = <<~T
          first

          # not a comment
        T
      end
    end
  RUBY

  let(:specs) do
    { "spec/widget_spec.rb" => %w[lib/samagotchi/widget.rb#spin lib/samagotchi/widget.rb#stop],
      "spec/spinner_spec.rb" => %w[lib/samagotchi/widget.rb#spin],
      "spec/slow_spec.rb" => %w[lib/samagotchi/widget.rb#stop lib/samagotchi/gadget.rb#go],
      "spec/gadget_spec.rb" => %w[lib/samagotchi/gadget.rb#go] }
  end
  let(:seconds) { { "spec/widget_spec.rb" => 2.0, "spec/spinner_spec.rb" => 0.5, "spec/slow_spec.rb" => 9.0, "spec/gadget_spec.rb" => 1.0 } }
  let(:load) { [] }
  let(:volatile) { [] }
  let(:spec_map) do
    keys = specs.values.flatten.uniq
    SpecMap.new("version" => 1, "sha" => "abc", "methods" => keys,
                "specs" => specs.to_h { |spec, m| [spec, { "t" => seconds[spec], "m" => m.map { |key| keys.index(key) } }] },
                "load" => load.map { |key| keys.index(key) }, "volatile" => volatile.map { |key| keys.index(key) })
  end
  let(:files) { specs.keys.to_h { |spec| [spec, ""] }.merge("lib/samagotchi/widget.rb" => WIDGET) }
  let(:base) { { "lib/samagotchi/widget.rb" => WIDGET } }
  let(:sides) { {} }

  def picks_for(*changed, map: spec_map) = described_class.new(map: map, tree: MapTree.new(files, base, sides), files: changed)
  def verdict(path = "lib/samagotchi/widget.rb") = picks_for(path).verdicts.first
  def changes(path = "lib/samagotchi/widget.rb", old: [], new: []) = sides[path] = { old: old, new: new }

  describe "verdicts" do
    it "answers a change inside a method the map knows, by its name and class" do
      changes(old: [7], new: [7])

      expect(verdict).to have_attributes(kind: :answered, names: %w[spin], labels: { "spin" => "Widget#spin" })
    end

    it "gives the whole file for a code line outside every method, on either side" do
      changes(old: [4], new: [])
      expect(verdict).to have_attributes(kind: :whole_file, why: "code outside a method changed")

      changes(old: [], new: [4])
      expect(verdict.kind).to eq(:whole_file)
    end

    it "counts a heredoc's line starting with # and its blank line as code, outside a method" do
      [17, 16].each do |line|
        changes(old: [line], new: [line])
        expect(verdict.kind).to eq(:whole_file)
      end
    end

    it "gives nothing for a change to comments and blank lines only" do
      changes(old: [2, 5], new: [2, 5, 9])

      expect(verdict).to have_attributes(kind: :nothing, why: "no code line changed")
    end

    it "answers a deleted method by its old name, from the base" do
      files["lib/samagotchi/widget.rb"] = WIDGET.sub("    def stop\n      TEXT\n    end\n\n", "")
      changes(old: [10, 11, 12, 13], new: [])

      expect(verdict).to have_attributes(kind: :answered, names: %w[stop])
      expect(picks_for("lib/samagotchi/widget.rb").picks.map(&:path)).to eq(%w[spec/slow_spec.rb spec/widget_spec.rb])
    end

    it "answers a moved method by its old name there and the whole file here" do
      files["lib/samagotchi/widget.rb"] = WIDGET.sub("    def stop\n      TEXT\n    end\n\n", "")
      files["lib/samagotchi/gadget.rb"] = "class Gadget\n  def go = 1\n\n  def stop = TEXT\nend\n"
      base["lib/samagotchi/gadget.rb"] = "class Gadget\n  def go = 1\nend\n"
      changes(old: [10, 11, 12, 13], new: [])
      changes("lib/samagotchi/gadget.rb", old: [], new: [3, 4])

      result = picks_for("lib/samagotchi/widget.rb", "lib/samagotchi/gadget.rb").verdicts
      expect(result.map { |v| [v.kind, v.why] }).to eq([[:answered, nil], [:whole_file, "Gadget#stop is not in the map"]])
    end

    it "gives the whole file for a deleted file" do
      files.delete("lib/samagotchi/widget.rb")
      changes(old: (1..20).to_a, new: [])

      expect(verdict).to have_attributes(kind: :whole_file, why: "deleted")
      expect(picks_for("lib/samagotchi/widget.rb").picks.map(&:path)).to eq(%w[spec/slow_spec.rb spec/spinner_spec.rb spec/widget_spec.rb])
    end

    it "gives the whole file for a load-time method, and says a volatile one" do
      load.push("lib/samagotchi/widget.rb#spin")
      volatile.push("lib/samagotchi/widget.rb#stop")
      changes(old: [7], new: [7])
      expect(verdict).to have_attributes(kind: :whole_file, why: "Widget#spin ran at load")

      changes(old: [11], new: [11])
      expect(verdict).to have_attributes(kind: :answered, volatile: ["Widget#stop"])
    end

    it "gives unknown without a map, for a file the map has no method of, and skips bundle and non-code files" do
      changes(old: [7], new: [7])
      expect(picks_for("lib/samagotchi/widget.rb", map: nil).verdicts.first).to have_attributes(kind: :unknown, why: "no spec map")

      files["lib/samagotchi/fresh.rb"] = "class Fresh\n  def x = 1\nend\n"
      changes("lib/samagotchi/fresh.rb", new: [1, 2, 3])
      expect(verdict("lib/samagotchi/fresh.rb")).to have_attributes(kind: :unknown, why: "the map has no method of it")
      expect(picks_for("lib/samagotchi/bundles/x/plugin.rb", "docs/a.md", "spec/widget_spec.rb").verdicts).to eq([])
    end

    it "gives the whole file without Prism" do
      allow(AffectedSpecs::ChangedDefs).to receive(:available?).and_return(false)
      changes(old: [7], new: [7])

      expect(verdict.kind).to eq(:whole_file)
    end
  end

  describe "the floor" do
    it "picks no caller of a changed floor method, says so in a note, and leaves it out of a whole file" do
      spec_map.data["floor"] = [spec_map.method_keys.index("lib/samagotchi/widget.rb#spin")]
      changes(old: [7], new: [7])
      picks = picks_for("lib/samagotchi/widget.rb")

      expect([picks.verdicts.first.kind, picks.picks]).to eq([:answered, []])
      expect(picks.notes).to eq(["floor: Widget#spin (lib/samagotchi/widget.rb) runs in nearly every spec file " \
                                 "(spec_helper's hooks): its callers are not picked, the full run covers it"])

      changes(old: [4], new: [4])
      expect(picks_for("lib/samagotchi/widget.rb").picks.map(&:path)).to eq(%w[spec/slow_spec.rb spec/widget_spec.rb])
    end
  end

  describe "#picks" do
    it "names each pick by the first changed method that ran it, required, and skips spec files the tree lacks" do
      files.delete("spec/spinner_spec.rb")
      changes(old: [7, 11], new: [7, 11])

      picks = picks_for("lib/samagotchi/widget.rb").picks
      expect(picks.map { |pick| [pick.path, pick.reason, pick.required] }).to eq(
        [["spec/widget_spec.rb", "executes Widget#spin (lib/samagotchi/widget.rb)", true],
         ["spec/slow_spec.rb", "executes Widget#stop (lib/samagotchi/widget.rb)", true]]
      )
    end
  end

  describe "#list" do
    def pick(path, reason, required: false) = AffectedSpecs::Pick.new(path: path, reason: reason, required: required)

    let(:picker_ruby) do
      [pick("spec/changed_spec.rb", "changed", required: true),
       pick("spec/widget_spec.rb", "named after lib/samagotchi/widget.rb"),
       pick("spec/architecture/class_cycle_spec.rb", "rule: cycles", required: true),
       pick("spec/name1_spec.rb", "name matches lib/samagotchi/widget.rb"),
       pick("spec/name2_spec.rb", "names Widget (lib/samagotchi/widget.rb)"),
       pick("spec/name3_spec.rb", "names Widget (lib/samagotchi/widget.rb)")]
    end

    it "orders the changed specs, the map's picks named after a changed file, the others cheapest first, the always picks, then the name picks" do
      changes(old: [7, 11], new: [7, 11])

      listing = picks_for("lib/samagotchi/widget.rb").list(picker_ruby, 16)
      expect(listing.ruby.map(&:path)).to eq(%w[spec/changed_spec.rb spec/widget_spec.rb spec/spinner_spec.rb spec/slow_spec.rb
                                                spec/architecture/class_cycle_spec.rb spec/name1_spec.rb spec/name2_spec.rb
                                                spec/name3_spec.rb])
      expect(listing.ruby[1].reason).to eq("executes Widget#spin (lib/samagotchi/widget.rb)")
      expect([listing.more, listing.executing]).to eq([0, 3])
    end

    it "never cuts the required picks: the cap takes the name picks only, the always ones not counted" do
      changes(old: [7, 11], new: [7, 11])

      zero = picks_for("lib/samagotchi/widget.rb").list(picker_ruby, 0)
      expect(zero.ruby.map(&:path)).to eq(%w[spec/changed_spec.rb spec/widget_spec.rb spec/spinner_spec.rb spec/slow_spec.rb
                                             spec/architecture/class_cycle_spec.rb])
      expect(zero.more).to eq(3)

      four = picks_for("lib/samagotchi/widget.rb").list(picker_ruby, 4)
      expect(four.ruby.map(&:path).last(2)).to eq(%w[spec/name1_spec.rb spec/name2_spec.rb])
      expect(four.more).to eq(1)
    end
  end
end
