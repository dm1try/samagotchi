# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../../script/spec_map/map"

# One real recording: `script/spec-map record -n 2` in a temp git repo whose
# spec files call a lib method in each way a spec reaches code (in the
# runner, a spawned ruby, a fork that exit!s, a child a signal kills, at load,
# a plain ruby requiring spec_helper, an rspec a spec starts), then one
# example per fact read from the map.
RSpec.describe "script/spec-map record" do
  def write(repo, path, text)
    FileUtils.mkdir_p(File.join(repo, File.dirname(path)))
    File.write(File.join(repo, path), text)
  end

  # A spawned ruby: the recorder comes in through RUBYOPT.
  def spawned(code) = "[RbConfig.ruby, '-I', File.expand_path('../lib', __dir__), '-e', #{code.dump}]"

  before(:context) do
    @repo = File.realpath(Dir.mktmpdir("spec-map-record-"))
    write(@repo, "lib/demo.rb", <<~RUBY)
      module Demo
        def self.called = 1
        def self.spawned = 1
        def self.forked = 1
        def self.killed = 1
        def self.at_load = 1
        def self.from_plain = 1
        def self.nested = 1
        def self.never = 1
      end
    RUBY
    write(@repo, "spec/spec_helper.rb", <<~RUBY)
      require #{File.expand_path("../../script/spec_map/rspec.rb", __dir__).dump} if ENV["SPEC_MAP_DIR"]
      $LOAD_PATH.unshift File.expand_path("../lib", __dir__)
      require "demo"
    RUBY
    write(@repo, ".rspec", "--require spec_helper\n")
    write(@repo, "spec/call_spec.rb", "RSpec.describe('call') { it { expect(Demo.called).to eq(1) } }\n")
    write(@repo, "spec/spawn_spec.rb", <<~RUBY)
      RSpec.describe('spawn') { it { expect(system(*#{spawned("require 'demo'; Demo.spawned")})).to be(true) } }
    RUBY
    write(@repo, "spec/fork_spec.rb", <<~RUBY)
      RSpec.describe('fork') do
        it { pid = fork { Demo.forked; exit!(0) }; expect(Process.wait2(pid).last.success?).to be(true) }
      end
    RUBY
    # Killed with no at_exit: only the recorder's tick wrote its part, so wait for it first.
    write(@repo, "spec/kill_spec.rb", <<~RUBY)
      RSpec.describe('kill') do
        it do
          pid = Process.spawn(*#{spawned("require 'demo'; Demo.killed; sleep")})
          deadline = Time.now + 20
          until Dir[File.join(ENV["SPEC_MAP_DIR"], "child-\#{pid}-*.json")].any? { |f| File.read(f).include?("killed") }
            raise "no part from \#{pid}" if Time.now > deadline
            IO.select(nil, nil, nil, 0.05)
          end
          Process.kill("KILL", pid)
          Process.wait(pid)
        end
      end
    RUBY
    write(@repo, "spec/load_spec.rb", "Demo.at_load\nRSpec.describe('load') { it { expect(1).to eq(1) } }\n")
    write(@repo, "spec/plain_spec.rb", <<~RUBY)
      RSpec.describe('plain') do
        it { expect(system(*#{spawned("require './spec/spec_helper'; Demo.from_plain")})).to be(true) }
      end
    RUBY
    write(@repo, "spec/inner/inner.rb", "RSpec.describe('inner') { it { expect(Demo.nested).to eq(1) } }\n")
    write(@repo, "spec/nested_spec.rb", <<~RUBY)
      RSpec.describe('nested') do
        it { expect(system(RbConfig.ruby, Gem.bin_path("rspec-core", "rspec"), "spec/inner/inner.rb", out: File::NULL)).to be(true) }
      end
    RUBY
    git = ->(*args) { Open3.capture2e("git", "-C", @repo, "-c", "user.name=x", "-c", "user.email=x@x", *args) }
    git.call("init", "-q", "-b", "main")
    git.call("add", "-A")
    git.call("commit", "-q", "-m", "demo")
    @sha = git.call("rev-parse", "HEAD").first.strip

    # None of an outer recording's variables (the script strips its -r from RUBYOPT).
    env = { "SPEC_MAP_DIR" => nil, "SPEC_MAP_ROOT" => nil, "SPEC_MAP_SPEC" => nil }
    @out, @err, @status = Open3.capture3(env, RbConfig.ruby, File.expand_path("../../script/spec-map", __dir__), "record", "-n", "2", chdir: @repo)
    @map = SpecMap.read(File.join(@repo, "tmp/spec_map.json"))
  end

  after(:context) { FileUtils.rm_rf(@repo) }

  def runners(name) = @map.specs_for("lib/demo.rb", [name])

  it "runs the suite green, prints the map's line and leaves no parts" do
    expect([@status.exitstatus, @err]).to eq([0, ""])
    expect(@out.lines.last).to match(/\Aspec-map: #{@sha[0, 9]}: 7 spec files, \d+ methods, 1 at load, 0 floor; 2 runner parts, \d+ child parts merged, 0 dropped; 0 volatile \(carried over\); 7 examples, 0 failures -> /)
    expect(@map.data.slice("sha", "dirty", "examples", "failures")).to eq("sha" => @sha, "dirty" => false, "examples" => 7, "failures" => 0)
    expect(Dir.glob(File.join(@repo, "tmp/spec_map_parts-*"))).to eq([])
  end

  it "has a row for every spec file, with its seconds" do
    expect(@map.spec_paths).to match_array(%w[call fork kill load nested plain spawn].map { |name| "spec/#{name}_spec.rb" })
    expect(@map.seconds("spec/kill_spec.rb")).to be > 0
  end

  it "credits a method called in the runner, a spawned ruby, a fork that exit!s and a killed child to their spec file" do
    expect(%w[called spawned forked killed].map { |name| runners(name) })
      .to eq([["spec/call_spec.rb"], ["spec/spawn_spec.rb"], ["spec/fork_spec.rb"], ["spec/kill_spec.rb"]])
  end

  it "keeps a plain ruby requiring spec_helper and an rspec a spec starts as children of the spec file" do
    expect([runners("from_plain"), runners("nested")]).to eq([["spec/plain_spec.rb"], ["spec/nested_spec.rb"]])
  end

  it "puts what ran while the spec files loaded in load, in no row, and has no key for a method nothing ran" do
    expect([@map.load_time?("lib/demo.rb", "at_load"), runners("at_load")]).to eq([true, []])
    expect(@map.knows?("lib/demo.rb", "never")).to be(false)
  end

  # It changes the repo and the map on disk; the other examples read @map.
  it "gives a new spec its row in a real affected-specs --run" do
    write(@repo, "spec/new_spec.rb", "RSpec.describe('new') { it { expect([Demo.called, system(*#{spawned("require 'demo'; Demo.nested")})]).to eq([1, true]) } }\n")
    env = { "SPEC_MAP_DIR" => nil, "SPEC_MAP_ROOT" => nil, "SPEC_MAP_SPEC" => nil }
    out, status = Open3.capture2e(env, RbConfig.ruby, File.expand_path("../../script/affected-specs", __dir__), "--run", chdir: @repo)

    expect([status.exitstatus, out.lines.last]).to eq([0, "affected-specs: green: 1 spec file\n"]), out
    map = SpecMap.read(File.join(@repo, "tmp/spec_map.json"))
    expect(map.methods_of("spec/new_spec.rb")).to eq(%w[lib/demo.rb#called lib/demo.rb#nested])
    expect(map.specs_for("lib/demo.rb", %w[called])).to eq(%w[spec/call_spec.rb spec/new_spec.rb])
  end
end
