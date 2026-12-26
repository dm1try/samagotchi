# frozen_string_literal: true

require "fileutils"
require "open3"
require "rbconfig"
require "stringio"
require "tmpdir"
require_relative "../../script/affected_specs/run"

# `script/affected-specs --run`: the order of the specs, the page tests
# beside them, the last line, and the rows the spec map gets. The specs' own
# commands are stood in for; the page tests are a small real process.
RSpec.describe AffectedSpecs::Run do
  let(:root) { File.realpath(Dir.mktmpdir("affected-run-")) }
  let(:map_file) { File.join(root, "tmp/spec_map.json") }
  let(:err) { StringIO.new }
  let(:commands) { [] }

  after { FileUtils.rm_rf(root) }

  def map(rows)
    SpecMap.new("version" => 1, "sha" => "abc", "dirty" => false, "failures" => 0, "methods" => %w[lib/a.rb#x lib/a.rb#y],
                "load" => [], "volatile" => [],
                "specs" => rows.transform_values { |seconds, m = [0]| { "t" => seconds, "m" => m } }).tap { |m| m.write(map_file) }
  end

  # Runs +files+; the block answers for each command (default: green).
  def run(files, map: nil, page_tests: nil, changed: [], map_file: nil, env: {}, jobs: 3, out: StringIO.new, shell: nil, &answer)
    shell ||= lambda do |recorder, *argv, **options|
      commands << argv
      File.write(options[:out], "#{argv.join(" ")}\n") if options[:out]
      answer ? yield(recorder, argv) : true
    end
    picks = AffectedSpecs::MapPicks.new(map: map, tree: nil, files: []) if map
    described_class.new(root: root, files: files, changed: changed, page_tests: page_tests, map_picks: picks, map_file: map_file,
                        jobs: jobs, err: err, shell: shell, env: env, out: out).call
  end

  def pages(script) = AffectedSpecs::PageTests.new(root, command: [RbConfig.ruby, "-e", script])

  def last_line = err.string.lines.last.chomp

  describe "the specs" do
    it "are one rspec up to 15 recorded seconds, and without a map" do
      expect(run(%w[spec/a_spec.rb spec/new_spec.rb], map: map("spec/a_spec.rb" => [14.0]))).to eq(0)
      expect(run(%w[spec/a_spec.rb])).to eq(0)

      expect(commands).to eq([%w[bundle exec rspec spec/a_spec.rb spec/new_spec.rb], %w[bundle exec rspec spec/a_spec.rb]])
      expect(last_line).to eq("affected-specs: green: 1 spec file")
    end

    it "are, above that, the best 15 seconds in one rspec, then the rest in parallel" do
      rows = { "spec/slow_spec.rb" => [40.0], "spec/a_spec.rb" => [9.0], "spec/b_spec.rb" => [9.0], "spec/c_spec.rb" => [5.0] }

      expect(run(rows.keys, map: map(rows))).to eq(0)
      expect(commands).to match([%w[bundle exec rspec spec/a_spec.rb spec/c_spec.rb],
                                 ["bundle", "exec", "parallel_rspec", "-n", "2", "--runtime-log", a_kind_of(String), "-o", "--format progress",
                                  "spec/slow_spec.rb", "spec/b_spec.rb"]])
    end

    it "start both batches together and print the first batch's output first" do
      rows = { "spec/slow_spec.rb" => [40.0], "spec/a_spec.rb" => [9.0], "spec/b_spec.rb" => [9.0] }
      ready = Queue.new
      out = StringIO.new
      shell = lambda do |_, *argv, **options|
        if argv.include?("parallel_rspec")
          ready << true
          label = "rest"
        else
          pop!(ready, "the rest batch to start", timeout: 1)
          label = "first"
        end
        File.write(options[:out], "#{label}\n") if options[:out]
        true
      end

      expect(run(rows.keys, map: map(rows), shell: shell, out: out)).to eq(0)
      expect(out.string).to eq("first\nrest\n")
    end

    it "are red when only the rest is red" do
      rows = { "spec/a_spec.rb" => [9.0], "spec/b_spec.rb" => [9.0] }

      expect(run(rows.keys, map: map(rows)) { |_, argv| !argv.include?("parallel_rspec") }).to eq(1)
      expect(last_line).to eq("affected-specs: RED: Ruby specs failed, see above (ran 2 spec files)")
    end

    it "keep one process when --jobs is one" do
      rows = { "spec/a_spec.rb" => [9.0], "spec/b_spec.rb" => [9.0] }

      expect(run(rows.keys, map: map(rows), jobs: 1)).to eq(0)
      expect(commands.map { |argv| argv[2] }).to eq(%w[rspec parallel_rspec])
      expect(commands.last).to include("-n", "1")
    end

    it "all run when the first are red: said before the rest, and in the last line" do
      rows = { "spec/a_spec.rb" => [9.0], "spec/b_spec.rb" => [9.0] }

      expect(run(rows.keys, map: map(rows)) { |_, argv| !argv.include?("spec/a_spec.rb") }).to eq(1)
      expect(commands.size).to eq(2)
      expect(err.string).to eq("affected-specs: RED already, see above; running the other 1 spec files\n" \
                               "affected-specs: RED: Ruby specs failed, see above (ran 2 spec files)\n")
    end

    it "are red when the command can't start" do
      expect(run(%w[spec/a_spec.rb]) { nil }).to eq(1)
    end
  end

  describe "the page tests" do
    it "make the run red alone, with what failed and a clear last line" do
      red = pages('puts "noise", "ℹ tests 3962", "✖ failing tests:", "✖ the button"; exit 1')
      FileUtils.mkdir_p(File.join(root, "node_modules"))

      expect(run(%w[spec/a_spec.rb], page_tests: red)).to eq(1)
      expect(err.string).to eq("✖ failing tests:\n✖ the button\n" \
                               "affected-specs: RED: page tests failed, see above (ran 1 spec file, all page tests (3962))\n")
    end

    it "say only their count when green, and run with no Ruby spec picked" do
      expect(run([], page_tests: pages('puts "noise", "ℹ tests 12"'))).to eq(0)
      expect(commands).to eq([])
      expect(err.string).to eq("affected-specs: green: all page tests (12)\n")
    end

    it "are red without npm, and say npm ci without node_modules" do
      expect(run([], page_tests: AffectedSpecs::PageTests.new(root, command: ["no-such-npm"]))).to eq(1)
      expect(err.string).to include("can't start no-such-npm")

      expect(run([], page_tests: pages("abort 'Cannot find package'"))).to eq(1)
      expect(err.string).to include("Cannot find package\nno node_modules in this checkout: run npm ci\n")
    end

    it "end with a run that is interrupted" do
      page_tests = pages("sleep 60")

      expect { run(%w[spec/a_spec.rb], page_tests: page_tests) { raise Interrupt } }.to raise_error(Interrupt)
      expect { Process.wait(-1, Process::WNOHANG) }.to raise_error(Errno::ECHILD)
    end
  end

  describe "process cleanup" do
    it "stop_all ends both children and leaves none behind" do
      shell = AffectedSpecs::ProcessShell.new
      files = Array.new(2) { |index| File.join(root, "child-#{index}.pid") }
      threads = files.map do |file|
        Thread.new do
          shell.call({}, RbConfig.ruby, "-e", "File.write(#{file.inspect}, Process.pid); sleep 60", chdir: root)
        end
      end
      wait_for("both child pid files", timeout: 2) { files.all? { |file| File.exist?(file) } }
      pids = files.map { |file| Integer(File.read(file)) }

      shell.stop_all
      threads.each(&:join)

      pids.each { |pid| expect { Process.kill(0, pid) }.to raise_error(Errno::ESRCH) }
    end
  end

  describe "the spec map's rows" do
    # A stand-in recorded run: a part with a row per spec file.
    def record(recorder, rows, failures: 0)
      records = [{ "runner" => 1 }, *rows.map { |spec, m| { "spec" => spec, "t" => 1.5, "m" => m } },
                 { "end" => true, "examples" => 1, "failures" => failures }]
      File.write(File.join(recorder.fetch("SPEC_MAP_DIR"), "runner-1.jsonl"), records.map { |r| "#{JSON.generate(r)}\n" }.join)
    end

    def row(spec) = SpecMap.read(map_file).methods_of(spec)

    it "are added for the green specs that have none, not for the others, and the part files go" do
      old = map("spec/a_spec.rb" => [1.0])
      status = run(%w[spec/a_spec.rb spec/new_spec.rb], map: old, map_file: map_file) do |recorder, _|
        record(recorder, { "spec/a_spec.rb" => ["lib/a.rb#y"], "spec/new_spec.rb" => ["lib/a.rb#y"] })
        true
      end

      expect(status).to eq(0)
      expect([row("spec/a_spec.rb"), row("spec/new_spec.rb")]).to eq([["lib/a.rb#x"], ["lib/a.rb#y"]])
      expect(err.string).to include("the spec map got the rows of spec/new_spec.rb\n")
      expect(Dir.children(File.join(root, "tmp"))).to contain_exactly("spec_map.json", "spec_map.json.lock")
    end

    it "are still added when the batches run together" do
      old = map("spec/a_spec.rb" => [9.0], "spec/b_spec.rb" => [9.0])

      expect(run(%w[spec/a_spec.rb spec/b_spec.rb spec/new_spec.rb], map: old, map_file: map_file) do |recorder, _|
        record(recorder, { "spec/new_spec.rb" => ["lib/a.rb#y"] }) if recorder["SPEC_MAP_DIR"]
        true
      end).to eq(0)
      expect(row("spec/new_spec.rb")).to eq(["lib/a.rb#y"])
    end

    it "are not added by a red run, nor without a map file, and nothing is recorded when every spec has one" do
      old = map("spec/a_spec.rb" => [1.0])
      before = File.read(map_file)

      run(%w[spec/new_spec.rb], map: old, map_file: map_file) { |recorder, _| record(recorder, { "spec/new_spec.rb" => [] }, failures: 1) && false }
      [[%w[spec/new_spec.rb], nil, {}], [%w[spec/a_spec.rb], map_file, {}], [%w[spec/new_spec.rb], map_file, { "SPEC_MAP_DIR" => "/x" }]]
        .each do |files, file, env|
          run(files, map: old, map_file: file, env: env) { |recorder, _| expect(recorder).to eq({}) }
        end
      expect(File.read(map_file)).to eq(before)
    end

    it "are written again for a changed spec whose row a --run wrote" do
      map("spec/a_spec.rb" => [1.0])
      [%w[lib/a.rb#x], %w[lib/a.rb#x lib/a.rb#y]].each do |methods|
        run(%w[spec/new_spec.rb], map: SpecMap.read(map_file), map_file: map_file, changed: %w[spec/new_spec.rb]) do |recorder, _|
          record(recorder, { "spec/new_spec.rb" => methods })
          true
        end
        expect(row("spec/new_spec.rb")).to eq(methods)
      end
    end

    it "never make a green run red: a recording that lost its runner is only said" do
      old = map("spec/a_spec.rb" => [1.0])

      expect(run(%w[spec/new_spec.rb], map: old, map_file: map_file)).to eq(0)
      expect(err.string).to start_with("affected-specs: no row added to the spec map: no runner part")
      expect(last_line).to eq("affected-specs: green: 1 spec file")
    end
  end
end
