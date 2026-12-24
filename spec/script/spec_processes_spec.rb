# frozen_string_literal: true

require "parallel_tests"
require "parallel_tests/rspec/runner"
require_relative "../../script/spec_map/command"
require_relative "../../script/spec_processes"

# How many processes the full suite gets (script/spec-map record, rake
# release:check).
RSpec.describe SpecProcesses do
  it "gives one per core, 16 at most" do
    counts = [2, 8, 16, 36].map { |cores| described_class.full_suite(env: {}, cores: cores) }

    expect(counts).to eq([%w[-n 2], %w[-n 8], %w[-n 16], %w[-n 16]])
  end

  it "says nothing when PARALLEL_TEST_PROCESSORS does" do
    expect(described_class.full_suite(env: { "PARALLEL_TEST_PROCESSORS" => "3" }, cores: 36)).to eq([])
    expect(described_class.full_suite(env: { "PARALLEL_TEST_PROCESSORS" => "" }, cores: 36)).to eq(%w[-n 16])
  end

  it "is script/spec-map record's default; its -n wins, over the env too" do
    argv = lambda do |n, env|
      SpecMap::Command.new([], dir: File.expand_path("../..", __dir__), env: env).send(:suite_command, n).take_while { |arg| arg != "spec" }
    end

    expect(argv.call(nil, {})).to eq(["bundle", "exec", "parallel_rspec", *described_class.full_suite(env: {})])
    expect(argv.call(nil, { "PARALLEL_TEST_PROCESSORS" => "3" })).to eq(%w[bundle exec parallel_rspec])
    expect(argv.call("5", { "PARALLEL_TEST_PROCESSORS" => "3" })).to eq(%w[bundle exec parallel_rspec -n 5])
  end

  describe ".balanced" do
    # The groups parallel_rspec makes of +files+ with the yielded arguments.
    def groups(map, files)
      described_class.balanced(map) do |args|
        ParallelTests::RSpec::Runner.tests_in_groups(files.dup, 2, runtime_log: args[1], quiet: true)
      end
    end

    it "hands parallel_rspec the map's seconds; a new spec file and one that is gone do no harm" do
      map = SpecMap.new("specs" => { "a_spec.rb" => { "t" => 9.0 }, "b_spec.rb" => { "t" => 1.0 }, "c_spec.rb" => { "t" => 2 },
                                     "d_spec.rb" => { "t" => 3.0 }, "gone_spec.rb" => { "t" => 50.0 } })

      expect(groups(map, %w[a_spec.rb b_spec.rb c_spec.rb d_spec.rb])).to contain_exactly(%w[a_spec.rb], %w[b_spec.rb c_spec.rb d_spec.rb])
      expect(groups(map, %w[a_spec.rb b_spec.rb c_spec.rb d_spec.rb new_spec.rb]).flatten).to match_array(%w[a b c d new].map { |n| "#{n}_spec.rb" })
    end

    it "gives no argument without a map" do
      expect(described_class.balanced(nil) { |args| args }).to eq([])
    end
  end
end
