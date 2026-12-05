# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "stringio"
require "tmpdir"
require_relative "../../script/spec_map/command"

# script/spec-map in process, on a temp git repo: show on a written map;
# record's refusals, with a stand-in suite that writes the part files.
RSpec.describe SpecMap::Command do
  let(:repo) { File.realpath(Dir.mktmpdir("spec-map-cli-")) }
  let(:map_file) { File.join(repo, "tmp/spec_map.json") }

  after { FileUtils.rm_rf(repo) }

  before do
    Open3.capture2e("git", "init", "-q", "-b", "main", repo)
    File.write(File.join(repo, ".gitignore"), "tmp/\n")
    Open3.capture2e("git", "-C", repo, "add", "-A")
    Open3.capture2e("git", "-C", repo, "-c", "user.name=x", "-c", "user.email=x@x", "commit", "-q", "-m", "x")
  end

  def run_command(*args, command: nil, env: {})
    out = StringIO.new
    err = StringIO.new
    status = described_class.new(args, out: out, err: err, dir: repo, command: command, env: env).run
    [status, out.string, err.string]
  end

  # A stand-in suite: writes +records+ as one runner part, then exits with +code+.
  def suite(records, code: 0)
    lines = records.map { |record| "#{JSON.generate(record)}\n" }.join
    [RbConfig.ruby, "-e", "File.write(File.join(ENV['SPEC_MAP_DIR'], 'runner-1.jsonl'), #{lines.dump}); exit #{code}"]
  end

  describe "show" do
    before do
      SpecMap.new("version" => 1, "sha" => "0123456789abc", "dirty" => false, "recorded_at" => "2026-12-05T10:00:00Z",
                  "failures" => 0, "methods" => %w[lib/a.rb#x lib/a.rb#y],
                  "specs" => { "spec/a_spec.rb" => { "t" => 1.5, "m" => [0, 1] }, "spec/b_spec.rb" => { "t" => 0.2, "m" => [0] } },
                  "load" => [], "volatile" => [1]).write(map_file)
    end

    it "says what a spec file executes, who executes a method or a file, and what the map lacks" do
      header = "map 012345678, recorded 2026-12-05T10:00:00Z, 0 failures\n"

      expect(run_command("show", "spec/a_spec.rb")).to eq([0, "#{header}spec/a_spec.rb: 2 methods, 1.5 s\n  lib/a.rb#x\n  lib/a.rb#y\n", ""])
      expect(run_command("show", "lib/a.rb#y")).to eq([0, "#{header}lib/a.rb#y: executed by 1 spec files (volatile)\n  spec/a_spec.rb\n", ""])
      expect(run_command("show", "lib/a.rb")[1]).to end_with("lib/a.rb: its methods executed by 2 spec files\n  spec/a_spec.rb\n  spec/b_spec.rb\n")
      expect(run_command("show", "lib/a.rb#z")[1]).to end_with("lib/a.rb#z: not in the map (never ran in the recording)\n")
      expect(run_command("show", "spec/c_spec.rb")[1]).to end_with("spec/c_spec.rb: no row and no method in the map\n")
    end

    it "reads --map FILE, and says when there is no map" do
      other = File.join(repo, "other.json")
      FileUtils.mv(map_file, other)

      expect(run_command("show", "spec/a_spec.rb")).to eq([1, "", "spec-map: no spec map at #{map_file} (script/spec-map record makes one)\n"])
      expect(run_command("show", "spec/a_spec.rb", "--map", other).first(2)).to eq([0, "map 012345678, recorded 2026-12-05T10:00:00Z, 0 failures\nspec/a_spec.rb: 2 methods, 1.5 s\n  lib/a.rb#x\n  lib/a.rb#y\n"])
    end
  end

  describe "record" do
    it "refuses bad arguments, a recording inside a recording, and a folder outside git" do
      expect(run_command("record", "-n", "x").first).to eq(2)
      expect(run_command("frob").first).to eq(2)
      expect(run_command("record", env: { "SPEC_MAP_DIR" => "/x" })).to eq([1, "", "spec-map: already inside a recording (SPEC_MAP_DIR is set)\n"])

      outside = File.realpath(Dir.mktmpdir("no-git-"))
      out = StringIO.new
      err = StringIO.new
      expect(described_class.new(["record"], out: out, err: err, dir: outside, env: {}).run).to eq(1)
      expect(err.string).to eq("spec-map: not in a git repository\n")
    ensure
      FileUtils.rm_rf(outside) if outside
    end

    it "writes nothing for a lost runner (a part without its end) or a suite that never started, and removes the parts" do
      lost = suite([{ "runner" => 1 }, { "spec" => "spec/a_spec.rb", "t" => 1, "m" => ["lib/a.rb#x"] }], code: 1)

      expect(run_command("record", command: lost))
        .to eq([1, "", "spec-map: runner part runner-1.jsonl has no end: a runner was lost; no map written\n"])
      expect(run_command("record", command: [RbConfig.ruby, "-e", "exit 1"]).last).to include("the suite never started; no map written")
      expect(File.exist?(map_file)).to be(false)
      expect(Dir.glob(File.join(repo, "tmp/spec_map_parts-*"))).to eq([])
    end

    it "writes nothing for an interrupted suite" do
      status, _, err = run_command("record", command: [RbConfig.ruby, "-e", "Process.kill('KILL', Process.pid)"])

      expect([status, err]).to eq([1, "spec-map: interrupted: no map written\n"])
      expect(File.exist?(map_file)).to be(false)
    end

    it "writes a red run's map stamped with its failures and exits with the suite's status" do
      red = suite([{ "runner" => 1 }, { "spec" => "spec/a_spec.rb", "t" => 1, "m" => ["lib/a.rb#x"] },
                   { "end" => true, "examples" => 3, "failures" => 1 }], code: 1)

      status, out, = run_command("record", command: red)

      expect(status).to eq(1)
      expect(out).to include("1 spec files, 1 methods, 0 at load, 0 floor; 1 runner parts, 0 child parts merged, 0 dropped; " \
                             "0 volatile (carried over); 3 examples, 1 failures")
      expect(SpecMap.read(map_file).data.slice("failures", "exit", "dirty")).to eq("failures" => 1, "exit" => 1, "dirty" => false)
    end

    it "computes volatile against a clean green map of the same commit, and marks a dirty tree" do
      green = ->(spec) { suite([{ "runner" => 1 }, { "spec" => spec, "t" => 1, "m" => ["lib/a.rb#x"] }, { "end" => true, "examples" => 1, "failures" => 0 }]) }

      expect(run_command("record", command: green.call("spec/a_spec.rb"))[1]).to include("0 volatile (carried over)")
      expect(run_command("record", command: green.call("spec/b_spec.rb"))[1]).to include("1 volatile (computed)")

      File.write(File.join(repo, "new.txt"), "")
      expect(run_command("record", command: green.call("spec/b_spec.rb"))[1]).to include("(dirty)").and include("1 volatile (carried over)")
    end
  end
end
