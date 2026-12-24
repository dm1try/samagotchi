# frozen_string_literal: true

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
end
