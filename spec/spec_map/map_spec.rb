# frozen_string_literal: true

require "json"
require "open3"
require "tmpdir"
require_relative "../../script/spec_map/map"

# SpecMap: merging a recording's part files into rows, the readers, the
# volatile list, and where the map is read from.
RSpec.describe SpecMap do
  let(:dir) { File.realpath(Dir.mktmpdir("spec-map-")) }

  after { FileUtils.rm_rf(dir) }

  def part(name, *records)
    File.write(File.join(dir, name), records.map { |record| "#{JSON.generate(record)}\n" }.join)
  end

  def runner(pid, *rows, examples: 3, failures: 0)
    part("runner-#{pid}.jsonl", { "runner" => pid }, *rows, { "end" => true, "examples" => examples, "failures" => failures })
  end

  def map(specs, sha: "abc", dirty: false, failures: 0, volatile: [], load: [])
    keys = specs.values.flatten.uniq
    data = { "version" => 1, "sha" => sha, "dirty" => dirty, "failures" => failures, "methods" => keys,
             "specs" => specs.transform_values { |m| { "t" => 1.0, "m" => m.map { |key| keys.index(key) } } },
             "load" => load.map { |key| keys.index(key) }, "volatile" => volatile.map { |key| keys.index(key) } }
    described_class.new(data)
  end

  describe ".merge" do
    it "unions the rows per spec file over runners, top-level groups and child parts, and sums their seconds" do
      runner(1, { "spec" => "spec/a_spec.rb", "t" => 1.0, "m" => ["lib/a.rb#x"] },
             { "load" => ["lib/boot.rb#go"] },
             { "spec" => "spec/a_spec.rb", "t" => 0.5, "m" => ["lib/a.rb#y"] })
      runner(2, { "spec" => "spec/b_spec.rb", "t" => 2.0, "m" => ["lib/a.rb#x", "lib/b.rb#z"] }, examples: 4, failures: 1)
      part("child-9-1.json", { "spec" => "spec/b_spec.rb", "m" => ["bin/chi#main"] })
      part("child-9-2.json", { "spec" => nil, "m" => ["lib/a.rb#x"] })
      part("child-9-3.json", { "spec" => "spec/gone_spec.rb", "m" => ["lib/a.rb#x"] })

      data = described_class.merge(dir)
      rows = data["specs"].transform_values { |row| [row["t"], row["m"].map { |id| data["methods"][id] }.sort] }

      expect(rows).to eq("spec/a_spec.rb" => [1.5, %w[lib/a.rb#x lib/a.rb#y]],
                         "spec/b_spec.rb" => [2.0, %w[bin/chi#main lib/a.rb#x lib/b.rb#z]])
      expect(data["load"].map { |id| data["methods"][id] }).to eq(["lib/boot.rb#go"])
      expect(data.slice("examples", "failures", "runners", "children", "dropped"))
        .to eq("examples" => 7, "failures" => 1, "runners" => 2, "children" => 1, "dropped" => 2)
    end

    it "refuses a runner part without its end marker, and a recording with no runner part" do
      expect { described_class.merge(dir) }.to raise_error(SpecMap::Refused, /no runner part/)

      runner(1, { "spec" => "spec/a_spec.rb", "t" => 1.0, "m" => [] })
      part("runner-2.jsonl", { "runner" => 2 }, { "spec" => "spec/b_spec.rb", "t" => 1.0, "m" => [] })
      expect { described_class.merge(dir) }.to raise_error(SpecMap::Refused, /runner-2.jsonl has no end/)
    end
  end

  describe "the readers" do
    subject(:spec_map) do
      map({ "spec/a_spec.rb" => %w[lib/a.rb#x lib/a.rb#y], "spec/b_spec.rb" => %w[lib/a.rb#x lib/b.rb#z] },
          load: %w[lib/b.rb#z], volatile: %w[lib/a.rb#y])
    end

    it "answers by method, by file, by spec, and says load and volatile methods" do
      expect(spec_map.specs_for("lib/a.rb", %w[x])).to eq(%w[spec/a_spec.rb spec/b_spec.rb])
      expect(spec_map.specs_for("lib/a.rb", %w[y nope])).to eq(%w[spec/a_spec.rb])
      expect(spec_map.specs_for("lib/a.rb", %w[nope])).to eq([])
      expect(spec_map.specs_for_file("lib/b.rb")).to eq(%w[spec/b_spec.rb])
      expect([spec_map.knows_file?("lib/a.rb"), spec_map.knows_file?("lib/c.rb")]).to eq([true, false])
      expect([spec_map.knows?("lib/a.rb", "y"), spec_map.knows?("lib/a.rb", "z")]).to eq([true, false])
      expect([spec_map.load_time?("lib/b.rb", "z"), spec_map.load_time?("lib/a.rb", "x")]).to eq([true, false])
      expect([spec_map.volatile?("lib/a.rb", "y"), spec_map.volatile?("lib/a.rb", "x")]).to eq([true, false])
      expect([spec_map.row?("spec/a_spec.rb"), spec_map.row?("spec/c_spec.rb")]).to eq([true, false])
      expect([spec_map.seconds("spec/a_spec.rb"), spec_map.seconds("spec/c_spec.rb")]).to eq([1.0, nil])
      expect(spec_map.methods_of("spec/b_spec.rb")).to eq(%w[lib/a.rb#x lib/b.rb#z])
    end
  end

  describe "the floor" do
    it "is the methods nearly every row has (spec_helper's hooks), and leaves a file's other callers out" do
      specs = (1..60).to_h { |i| ["spec/s#{i}_spec.rb", { "t" => 1.0, "m" => i == 1 ? [0, 1] : [0] }] }
      data = { "version" => 1, "methods" => %w[lib/log.rb#reset! lib/log.rb#tag], "specs" => specs }
      data["floor"] = described_class.floor_of(specs)
      spec_map = described_class.new(data)

      expect(data["floor"]).to eq([0])
      expect([spec_map.floor?("lib/log.rb", "reset!"), spec_map.floor?("lib/log.rb", "tag")]).to eq([true, false])
      expect(spec_map.specs_for_file("lib/log.rb")).to eq(%w[spec/s1_spec.rb])
      expect(described_class.floor_of(specs.first(49).to_h)).to eq([])
    end
  end

  describe "#fill_volatile" do
    let(:old) { map({ "spec/a_spec.rb" => %w[lib/a.rb#x lib/a.rb#y], "spec/b_spec.rb" => %w[lib/a.rb#x] }, volatile: %w[lib/a.rb#x]) }

    it "computes the methods whose spec files differ from a clean green map of the same commit" do
      new = map({ "spec/a_spec.rb" => %w[lib/a.rb#x], "spec/b_spec.rb" => %w[lib/a.rb#x lib/a.rb#y lib/b.rb#z] })

      expect(new.fill_volatile(old)).to eq([2, "computed"])
      expect(%w[x y].map { |name| new.volatile?("lib/a.rb", name) } + [new.volatile?("lib/b.rb", "z")]).to eq([false, true, true])
    end

    it "leaves out a spec file whose row a --run added" do
      old.add_rows({ "methods" => %w[lib/a.rb#y], "specs" => { "spec/n_spec.rb" => { "t" => 1.0, "m" => [0] } } }, %w[spec/n_spec.rb])
      same = map({ "spec/a_spec.rb" => %w[lib/a.rb#x lib/a.rb#y], "spec/b_spec.rb" => %w[lib/a.rb#x] })

      expect(same.fill_volatile(old)).to eq([0, "computed"])
    end

    it "carries the old list over (the keys the new map has) for another commit, a dirty or a red map" do
      [{ sha: "def" }, { dirty: true }, { failures: 2 }].each do |stamp|
        new = map({ "spec/a_spec.rb" => %w[lib/a.rb#y], "spec/b_spec.rb" => %w[lib/a.rb#x] }, **stamp)

        expect(new.fill_volatile(old)).to eq([1, "carried over"])
        expect(new.volatile?("lib/a.rb", "x")).to be(true)
      end
      expect(map({ "spec/a_spec.rb" => %w[lib/b.rb#z] }, sha: "def").fill_volatile(old)).to eq([0, "carried over"])
      expect(map({ "spec/a_spec.rb" => %w[lib/b.rb#z] }).fill_volatile(nil)).to eq([0, "carried over"])
    end
  end

  describe ".add_rows" do
    let(:file) { File.join(dir, "spec_map.json") }

    def data(specs)
      keys = specs.values.flatten.uniq
      { "methods" => keys, "specs" => specs.transform_values { |m| { "t" => 2.0, "m" => m.map { |key| keys.index(key) } } } }
    end

    it "adds a row for a spec file without one, marked, and leaves a recording's row alone" do
      map({ "spec/a_spec.rb" => %w[lib/a.rb#x lib/a.rb#y] }).write(file)
      new = data("spec/n_spec.rb" => %w[lib/a.rb#y], "spec/a_spec.rb" => %w[lib/a.rb#y])

      expect(described_class.add_rows(file, new, %w[spec/n_spec.rb spec/a_spec.rb spec/not_run_spec.rb])).to eq(%w[spec/n_spec.rb])
      written = described_class.read(file)
      expect(written.specs_for("lib/a.rb", %w[y])).to eq(%w[spec/a_spec.rb spec/n_spec.rb])
      expect(written.specs_for("lib/a.rb", %w[x])).to eq(%w[spec/a_spec.rb])
      expect([written.seconds("spec/n_spec.rb"), written.by_run?("spec/n_spec.rb"), written.by_run?("spec/a_spec.rb")]).to eq([2.0, true, false])
    end

    it "takes a new file's methods, not a new method of a file the map has: a change to that one still picks the whole file" do
      map({ "spec/a_spec.rb" => %w[lib/a.rb#x] }).write(file)
      described_class.add_rows(file, data("spec/n_spec.rb" => %w[lib/a.rb#new lib/n.rb#go lib/a.rb#x]), %w[spec/n_spec.rb])

      written = described_class.read(file)
      expect(written.methods_of("spec/n_spec.rb")).to eq(%w[lib/a.rb#x lib/n.rb#go])
      expect(written.knows?("lib/a.rb", "new")).to be(false)
      expect(written.specs_for_file("lib/n.rb")).to eq(%w[spec/n_spec.rb])
    end

    it "keeps every row when several processes add theirs at once" do
      map({ "spec/a_spec.rb" => %w[lib/a.rb#x] }).write(file)
      pids = (1..6).map do |i|
        fork do
          5.times { |n| described_class.add_rows(file, data("spec/p#{i}_#{n}_spec.rb" => %w[lib/a.rb#x]), ["spec/p#{i}_#{n}_spec.rb"]) }
          exit!(0)
        end
      end

      expect(pids.map { |pid| Process.wait2(pid).last.success? }).to all(be(true))
      expect(described_class.read(file).spec_paths.size).to eq(31)
    end

    it "leaves the old map whole when a writer dies before its rename, and its lock does not stay" do
      map({ "spec/a_spec.rb" => %w[lib/a.rb#x] }).write(file)
      pid = fork do
        File.singleton_class.prepend(Module.new { def rename(*) = Process.kill("KILL", Process.pid) })
        described_class.add_rows(file, data("spec/n_spec.rb" => %w[lib/a.rb#x]), %w[spec/n_spec.rb])
      end

      expect(Process.wait2(pid).last.termsig).to eq(9)
      expect(described_class.read(file).spec_paths).to eq(%w[spec/a_spec.rb])
      expect(described_class.add_rows(file, data("spec/m_spec.rb" => %w[lib/a.rb#x]), %w[spec/m_spec.rb])).to eq(%w[spec/m_spec.rb])
    end

    it "makes no map where there is none" do
      expect(described_class.add_rows(file, data("spec/n_spec.rb" => %w[lib/a.rb#x]), %w[spec/n_spec.rb])).to eq([])
      expect(File.exist?(file)).to be(false)
    end
  end

  describe ".load and .read" do
    def git(*args)
      out, status = Open3.capture2e("git", "-C", dir, "-c", "user.name=x", "-c", "user.email=x@x", *args)
      raise out unless status.success?

      out
    end

    it "reads the main checkout's tmp/spec_map.json from a worktree's root, never the current folder" do
      git("init", "-q", "-b", "main")
      git("commit", "-q", "--allow-empty", "-m", "x")
      worktree = "#{dir}-wt"
      git("worktree", "add", "-q", worktree)
      map({ "spec/a_spec.rb" => %w[lib/a.rb#x] }, sha: "fromdisk").write(File.join(dir, "tmp/spec_map.json"))

      expect(described_class.path(worktree)).to eq(File.join(dir, "tmp/spec_map.json"))
      expect(described_class.load(worktree).sha).to eq("fromdisk")
      expect(described_class.load(dir).specs_for("lib/a.rb", %w[x])).to eq(%w[spec/a_spec.rb])
    ensure
      FileUtils.rm_rf(worktree)
    end

    it "gives nil for no map, an unreadable one, another version, and outside git" do
      git("init", "-q", "-b", "main")
      file = File.join(dir, "tmp/spec_map.json")
      expect(described_class.load(dir)).to be_nil

      FileUtils.mkdir_p(File.dirname(file))
      File.write(file, "{not json")
      expect(described_class.load(dir)).to be_nil

      File.write(file, JSON.generate("version" => 2, "methods" => [], "specs" => {}))
      expect(described_class.load(dir)).to be_nil

      outside = File.realpath(Dir.mktmpdir("no-git-"))
      expect(described_class.load(outside)).to be_nil
    ensure
      FileUtils.rm_rf(outside) if outside
    end
  end
end
