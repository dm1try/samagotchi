# frozen_string_literal: true

require "fileutils"
require "open3"
require "rbconfig"
require "stringio"
require "tmpdir"
require_relative "../../script/affected_specs/cli"

# script/affected-specs on a temp git repo: the default range (merge-base
# with main, uncommitted and untracked files), A..B, --why, --cap.
RSpec.describe AffectedSpecs::CLI do
  # Said whenever a change has no Ruby picks: a bare `rspec` runs everything.
  NO_RUBY_PICKS = "affected-specs: no Ruby specs picked; a bare `bundle exec rspec` runs the whole suite\n"
  # Said with --why or --run when there is no spec map.
  NO_MAP_NOTE = "affected-specs: no spec map (script/spec-map record makes one): name matches only\n"

  let(:repo) { File.realpath(Dir.mktmpdir("affected-specs-")) }
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }

  after { FileUtils.rm_rf(repo) }

  def git(*args)
    output, status = Open3.capture2e("git", "-C", repo, "-c", "user.name=x", "-c", "user.email=x@x", *args)
    raise output unless status.success?

    output
  end

  def write(path, text = "")
    FileUtils.mkdir_p(File.join(repo, File.dirname(path)))
    File.write(File.join(repo, path), text)
  end

  def commit(message)
    git("add", "-A")
    git("commit", "-q", "-m", message)
    git("rev-parse", "HEAD").strip
  end

  # A fresh stdout and stderr per run.
  def run_cli(*args)
    stdout = StringIO.new
    stderr = StringIO.new
    [described_class.new(args, out: stdout, err: stderr, dir: repo).run, stdout.string, stderr.string]
  end

  before do
    git("init", "-q", "-b", "main")
    write("lib/samagotchi/widget.rb", "module Samagotchi\n  class Widget\n  end\nend\n")
    write("lib/samagotchi/gadget.rb", "module Samagotchi\n  class Gadget\n  end\nend\n")
    write("spec/widget_spec.rb", "Samagotchi::Widget")
    write("spec/gadget_spec.rb", "Samagotchi::Gadget")
    write("spec/uses_widget_spec.rb", "Widget.new")
    write("spec/web/public/panel.test.js")
    @base = commit("init")
    git("checkout", "-q", "-b", "feat")
  end

  it "says no Ruby specs were picked when nothing changed, and prints nothing on stdout" do
    expect(run_cli).to eq([0, "", NO_RUBY_PICKS])
  end

  it "takes the branch's commits, uncommitted and untracked files by default" do
    write("lib/samagotchi/widget.rb", "module Samagotchi\n  class Widget\n    def x = 1\n  end\nend\n")
    commit("widget")
    write("spec/gadget_spec.rb", "Samagotchi::Gadget # edited")
    write("spec/new_spec.rb")

    expect(run_cli).to eq([0, "spec/gadget_spec.rb\nspec/new_spec.rb\nspec/widget_spec.rb\nspec/uses_widget_spec.rb\n", ""])
  end

  it "takes A..B and prints reasons, the page tests' files and the web hint with --why" do
    write("lib/samagotchi/web/public/panel.js")
    write("lib/samagotchi/gadget.rb", "module Samagotchi\n  class Gadget\n    def y = 2\n  end\nend\n")
    head = commit("web")
    write("lib/samagotchi/widget.rb", "# uncommitted, not in the range")

    status, stdout, stderr = run_cli("#{@base}..#{head}", "--why")

    expect(status).to eq(0)
    expect(stdout).to eq("spec/gadget_spec.rb  # named after lib/samagotchi/gadget.rb\n")
    expect(stderr).to eq(<<~TEXT)
      affected-specs: page tests: all of them, npm test (changed: lib/samagotchi/web/public/panel.js)
      affected-specs: web frontend changed: also run npm run lint and npm run e2e before handing over
      #{NO_MAP_NOTE.chomp}
    TEXT
  end

  it "warns on stderr for a frontend-only change: no Ruby picks, so nothing to run" do
    write("lib/samagotchi/web/public/panel.js")
    head = commit("web")

    status, stdout, stderr = run_cli("#{@base}..#{head}")

    expect(status).to eq(0)
    expect(stdout).to eq("")
    expect(stderr).to eq(<<~TEXT)
      #{NO_RUBY_PICKS.chomp}
      affected-specs: page tests: all of them, npm test (changed: lib/samagotchi/web/public/panel.js)
      affected-specs: web frontend changed: also run npm run lint and npm run e2e before handing over
    TEXT
  end

  it "hints from the lines a changed spec adds (git diff -U0), numbered, and from an untracked spec's every line" do
    write("spec/widget_spec.rb", "Samagotchi::Widget\nworker = Thread.new { 1 }\n")
    commit("a thread, already there")
    base = git("rev-parse", "HEAD").strip
    write("spec/widget_spec.rb", "Samagotchi::Widget\nworker = Thread.new { 1 }\nexpect(took).to be < 0.2\nserver.start\n")
    write("spec/new_spec.rb", "x\npid = Process.spawn(\"ruby\")\n")

    _, _, stderr = run_cli(base)
    timing = stderr.lines(chomp: true).grep(/timing:/).map { |line| line[/timing: \S+ \S+( \S+)?/] }
    expect(timing).to contain_exactly("timing: spec/widget_spec.rb:4 calls .start", "timing: spec/widget_spec.rb:3 adds a",
                                      "timing: spec/new_spec.rb:2 spawns a")

    commit("more")
    _, _, ranged = run_cli("#{base}..HEAD")
    expect(ranged.lines.grep(/timing:/).size).to eq(3)
  end

  it "prints a hub method's line and a skipped tier's note only with --why, a hub class's hint always" do
    write("lib/samagotchi/widget.rb", "module Samagotchi\n  class Widget\n    def spin_all = 1\n  end\nend\n")
    (1..(AffectedSpecs::HUB_SPECS + 1)).each { |i| write("spec/hub#{i}_spec.rb", "Widget.new.spin_all") }
    commit("hubs")
    write("lib/samagotchi/widget.rb", "module Samagotchi\n  class Widget\n    def spin_all = 2\n  end\nend\n")
    method_hub = "affected-specs: hub: method spin_all (lib/samagotchi/widget.rb) is named in 41 spec files\n"
    class_hub = "affected-specs: hub: Widget (lib/samagotchi/widget.rb) is named in 43 spec files; the full run covers it\n"

    _, _, plain = run_cli("HEAD")
    expect(plain).to eq(class_hub)
    _, _, why = run_cli("HEAD", "--why")
    expect(why).to eq(class_hub + method_hub + NO_MAP_NOTE)

    allow(AffectedSpecs::ChangedDefs).to receive(:available?).and_return(false)
    expect(run_cli("HEAD")[2]).to eq(class_hub)
    expect(run_cli("HEAD", "--why")[2]).to eq("#{class_hub}affected-specs: callers tier skipped: needs prism >= 1.0\n#{NO_MAP_NOTE}")
  end

  it "caps the list and says how many more there are" do
    write("spec/widget_spec.rb", "edited")
    write("spec/gadget_spec.rb", "edited")

    expect(run_cli("--cap", "1")).to eq([0, "spec/gadget_spec.rb\n", "affected-specs: 1 more (--all lists them)\n"])
  end

  it "lists an always rule's picks beyond the cap too, and counts only what is left out" do
    write("spec/log_spec.rb")
    commit("a spec an always rule picks for every lib file")
    write("lib/samagotchi/widget.rb", "module Samagotchi\n  class Widget\n    def x = 1\n  end\nend\n")

    expect(run_cli("HEAD", "--cap", "1"))
      .to eq([0, "spec/widget_spec.rb\nspec/log_spec.rb\n", "affected-specs: 1 more (--all lists them)\n"])
  end

  it "refuses a bad revision" do
    status, stdout, stderr = run_cli("nope..HEAD")

    expect([status, stdout, stderr]).to eq([2, "", "affected-specs: bad range nope..HEAD\n"])
  end

  it "falls back to origin/main, then to the uncommitted changes alone, saying so" do
    write("spec/widget_spec.rb", "edited")
    commit("widget spec")
    write("spec/gadget_spec.rb", "edited")
    git("branch", "-m", "main", "trunk")

    expect(run_cli).to eq([0, "spec/gadget_spec.rb\n", "affected-specs: no main or origin/main; only uncommitted changes\n"])

    git("update-ref", "refs/remotes/origin/main", @base)
    expect(run_cli).to eq([0, "spec/gadget_spec.rb\nspec/widget_spec.rb\n", ""])
  end

  it "compares a single REV with the working tree" do
    write("spec/widget_spec.rb", "edited")
    middle = commit("widget spec")
    write("spec/gadget_spec.rb", "edited")

    expect(run_cli(middle)).to eq([0, "spec/gadget_spec.rb\n", ""])
    expect(run_cli(@base)).to eq([0, "spec/gadget_spec.rb\nspec/widget_spec.rb\n", ""])
  end

  it "takes A...B from their merge-base" do
    write("spec/widget_spec.rb", "edited")
    head = commit("feat")
    git("checkout", "-q", "main")
    write("spec/gadget_spec.rb", "edited on main")
    commit("main moves on")
    git("checkout", "-q", "feat")

    expect(run_cli("main...#{head}")).to eq([0, "spec/widget_spec.rb\n", ""])
  end

  it "skips a pick this checkout doesn't have" do
    write("spec/later_spec.rb")
    later = commit("later")
    git("checkout", "-q", @base)

    expect(run_cli("#{@base}..#{later}")).to eq(
      [0, "", "affected-specs: not in this checkout, skipped: spec/later_spec.rb\n#{NO_RUBY_PICKS}"]
    )
  end

  it "runs nothing with --run when nothing is picked, saying so" do
    cli = described_class.new(["--run"], out: out, err: err, dir: repo, shell: ->(*) { raise "ran" })

    expect(cli.run).to eq(0)
    expect(out.string).to eq("")
    expect(err.string).to eq(NO_RUBY_PICKS + NO_MAP_NOTE)
  end

  it "clears the leftover-thread logs before a --run and sums what the run left into one hint" do
    write("lib/samagotchi/widget.rb", "module Samagotchi\n  class Widget\n    def spin = 1\n  end\nend\n")
    write("tmp/thread_leftovers7.log", "./spec/old_spec.rb:1\tstale x9\n")
    shell = lambda do |*, **|
      expect(File).not_to exist(File.join(repo, "tmp/thread_leftovers7.log"))
      write("tmp/thread_leftovers.log", "./spec/widget_spec.rb:3\tweb/app.rb:12 x2, session-hub x1\n")
      write("tmp/thread_leftovers2.log", "./spec/gadget_spec.rb:9\tweb/app.rb:12 x1\n")
      true
    end

    expect(described_class.new(["--run", "--no-map"], out: out, err: err, dir: repo, shell: shell).run).to eq(0)
    hint = err.string.lines(chomp: true).grep(/left threads/)
    expect(hint.size).to eq(1)
    expect(hint.first).to start_with("affected-specs: timing: 2 examples left threads running (tmp/thread_leftovers*.log): " \
                                     "web/app.rb:12 x3, session-hub x1; ")
    expect(hint.first).to include("./spec/widget_spec.rb:3", "./spec/gadget_spec.rb:9")
    expect(hint.first).not_to include("stale")
  end

  it "says nothing of threads when the run left none" do
    write("lib/samagotchi/widget.rb", "module Samagotchi\n  class Widget\n    def spin = 1\n  end\nend\n")
    expect(described_class.new(["--run", "--no-map"], out: out, err: err, dir: repo, shell: ->(*, **) { true }).run).to eq(0)
    expect(err.string).not_to include("left threads")
  end

  it "runs the page tests with --run for a page change no Ruby spec is picked for: red when they are" do
    write("lib/samagotchi/web/public/panel.js")
    page = [RbConfig.ruby, "-e", "exit 1"]

    expect(described_class.new(["--run"], out: out, err: err, dir: repo, shell: ->(*) { raise "ran" }, page_command: page).run).to eq(1)
    expect(err.string).to include("affected-specs: page tests: all of them (changed: lib/samagotchi/web/public/panel.js)\n")
      .and end_with("affected-specs: RED: page tests failed, see above (ran all page tests)\n")
  end

  it "refuses a negative --cap" do
    status, stdout, stderr = run_cli("--cap", "-1")

    expect([status, stdout]).to eq([2, ""])
    expect(stderr).to start_with("affected-specs: invalid argument: --cap -1\nusage:")
  end

  describe "with a spec map" do
    let(:map_file) { File.join(repo, "map.json") }

    # spinner_spec executes Widget#spin; widget_spec executes spin and stop;
    # gone_spec, a spec file the tree lacks, executes spin; big_spec makes
    # the suite 14 s.
    def write_map(file = map_file, sha: git("rev-parse", "HEAD").strip, failures: 0, dirty: false)
      keys = %w[lib/samagotchi/widget.rb#spin lib/samagotchi/widget.rb#stop]
      SpecMap.new("version" => 1, "sha" => sha, "dirty" => dirty, "recorded_at" => "2026-12-05T10:00:00Z",
                  "failures" => failures, "methods" => keys, "load" => [], "volatile" => [],
                  "specs" => { "spec/spinner_spec.rb" => { "t" => 1.0, "m" => [0] }, "spec/widget_spec.rb" => { "t" => 2.0, "m" => [0, 1] },
                               "spec/gone_spec.rb" => { "t" => 1.0, "m" => [0] }, "spec/big_spec.rb" => { "t" => 10.0, "m" => [] } }).write(file)
    end

    before do
      write("lib/samagotchi/widget.rb", "module Samagotchi\n  class Widget\n    def spin = 1\n\n    def stop = 2\n  end\nend\n")
      write("spec/spinner_spec.rb", "")
      commit("widget")
      write_map
      File.write(File.join(repo, ".git/info/exclude"), "map.json\ntmp/\n")
      write("lib/samagotchi/widget.rb", "module Samagotchi\n  class Widget\n    def spin = 3\n\n    def stop = 2\n  end\nend\n")
    end

    it "lists the specs that execute the change first, then the name picks, and says what the answer rests on" do
      status, stdout, stderr = run_cli("HEAD", "--map", map_file, "--why")

      expect(status).to eq(0)
      expect(stdout).to eq(<<~TEXT)
        spec/widget_spec.rb  # executes Widget#spin (lib/samagotchi/widget.rb)
        spec/spinner_spec.rb  # executes Widget#spin (lib/samagotchi/widget.rb)
        spec/uses_widget_spec.rb  # name matches lib/samagotchi/widget.rb
      TEXT
      expect(stderr).to eq("affected-specs: map #{git("rev-parse", "HEAD").strip[0, 9]} (2026-12-05, 0 behind this base): " \
                           "1 file answered, 0 whole files, 0 unknown; 2 spec files execute the change, 1 more by name; about 4 s recorded\n")
    end

    it "says when the picks take more than half of the recorded suite" do
      SpecMap.read(map_file).tap { |map| map.data["specs"]["spec/uses_widget_spec.rb"] = { "t" => 10.0, "m" => [] } }.write(map_file)

      expect(run_cli("HEAD", "--map", map_file).last)
        .to end_with("about 13 s recorded; more than half of the suite: script/spec-map record costs about the same\n")
    end

    it "never cuts the map's picks with --cap" do
      expect(run_cli("HEAD", "--map", map_file, "--cap", "0").first(2)).to eq([0, "spec/widget_spec.rb\nspec/spinner_spec.rb\n"])
    end

    it "reads the main checkout's map by default from the checkout it runs on, never the current folder, and none with --no-map" do
      write_map(File.join(repo, "tmp/spec_map.json"))
      worktree = "#{repo}-wt"
      git("worktree", "add", "-q", "-b", "wt", worktree)
      FileUtils.cp(File.join(repo, "lib/samagotchi/widget.rb"), File.join(worktree, "lib/samagotchi/widget.rb"))

      [repo, worktree].each do |dir|
        stdout = StringIO.new
        stderr = StringIO.new
        expect(described_class.new(["HEAD"], out: stdout, err: stderr, dir: dir).run).to eq(0)
        expect(stdout.string).to start_with("spec/widget_spec.rb\nspec/spinner_spec.rb\n")
        expect(stderr.string).to start_with("affected-specs: map ")
      end
      expect(run_cli("HEAD", "--no-map", "--why"))
        .to eq([0, "spec/widget_spec.rb  # named after lib/samagotchi/widget.rb\nspec/uses_widget_spec.rb  # name matches lib/samagotchi/widget.rb\n", ""])
    ensure
      FileUtils.rm_rf(worktree)
    end

    it "says a map recorded red, on a dirty tree, behind, or at a commit this clone lacks" do
      write_map(sha: @base, failures: 2, dirty: true)
      expect(run_cli("HEAD", "--map", map_file).last).to include("(2026-12-05, 1 behind this base, recorded red: 2 failures, recorded on a dirty tree)")

      write_map(sha: "0" * 40)
      expect(run_cli("HEAD", "--map", map_file).last).to include("(2026-12-05, at a commit this clone lacks)")

      git("commit", "-q", "--allow-empty", "-m", "ahead")
      write_map(sha: git("rev-parse", "HEAD").strip)
      git("reset", "-q", "--soft", "HEAD^")
      expect(run_cli("HEAD", "--map", map_file).last).to include("0 behind, 1 ahead of this base")
    end

    it "refuses a --map it cannot read" do
      expect(run_cli("--map", File.join(repo, "nope.json"))).to eq([2, "", "affected-specs: cannot read the spec map #{repo}/nope.json\n"])
    end

    it "runs the list in its order, and gives the clone's map a row for the green specs it has none for, never a --map's" do
      own = File.join(repo, "tmp/spec_map.json")
      write_map(own)
      runs = []
      shell = lambda do |recorder, *argv, **|
        runs << argv
        next true if recorder.empty?

        File.write(File.join(recorder["SPEC_MAP_DIR"], "runner-1.jsonl"),
                   %({"spec":"spec/uses_widget_spec.rb","t":1,"m":["lib/samagotchi/widget.rb#stop"]}\n{"end":true}\n))
        true
      end
      [["--map", map_file], []].each do |args|
        expect(described_class.new(["HEAD", "--run", *args], out: out, err: err, dir: repo, shell: shell, env: {}).run).to eq(0)
      end

      expect(runs).to eq([%w[bundle exec rspec spec/widget_spec.rb spec/spinner_spec.rb spec/uses_widget_spec.rb]] * 2)
      expect([map_file, own].map { |file| SpecMap.read(file).row?("spec/uses_widget_spec.rb") }).to eq([false, true])
      expect(err.string).to end_with("affected-specs: green: 3 spec files\n")
    end

    it "audits a failures log: picked, beyond the cap, or missed with what the map knows" do
      log = File.join(repo, "failures.log")
      File.write(log, "rspec ./spec/widget_spec.rb:3 # x\nrspec ./spec/uses_widget_spec.rb:1 # y\nspec/gadget_spec.rb:9\nspec/gone_spec.rb\n")

      status, stdout, = run_cli("HEAD", "--map", map_file, "--cap", "0", "--audit", log)

      expect(status).to eq(0)
      expect(stdout).to eq(<<~TEXT)
        affected-specs: 4 failing spec files named in #{log}
        picked: spec/widget_spec.rb  # executes Widget#spin (lib/samagotchi/widget.rb)
        beyond the cap: spec/uses_widget_spec.rb  # name matches lib/samagotchi/widget.rb
        missed: spec/gadget_spec.rb  # no row in the map (newer than it, or it ran no example)
        missed: spec/gone_spec.rb  # a row; it executes lib/samagotchi/widget.rb (answered)
      TEXT
      expect(run_cli("HEAD", "--no-map", "--audit", log)[1]).to include("missed: spec/gadget_spec.rb  # no spec map\n")
    end
  end

  it "runs as script/affected-specs without Bundler, from a subfolder" do
    write("spec/widget_spec.rb", "edited")
    script = File.expand_path("../../script/affected-specs", __dir__)
    env = { "RUBYOPT" => nil, "BUNDLE_GEMFILE" => nil }

    stdout, stderr, status = Open3.capture3(env, script, chdir: File.join(repo, "lib"))

    expect([stdout, stderr, status.exitstatus]).to eq(["spec/widget_spec.rb\n", "", 0])
  end
end
