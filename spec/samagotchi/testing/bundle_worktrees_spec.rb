# frozen_string_literal: true

require "spec_helper"
require "samagotchi/testing"

# A bundle that keeps something in its data dir (shared by every session on
# the machine) says whose it is, and proves it: a spec of its own uses
# sandbox.worktrees (known in the other worktree? unknown elsewhere?), or it
# is listed here with why not. docs/plugins.md, "What am I saving, and who
# owns it?".
RSpec.describe "Shipped bundles' data dirs and worktrees" do
  reasons = {
    "claude-peer" => "saves nothing there: it only names the folder in a permission rule it shows",
    "codex-peer" => "saves nothing there: it only finds the machine's one mailbox from it",
    "memory-history" => "one history of the machine's memories folder, whatever project a session is in",
    "skills" => "keyed by the last part of ctx.project.memories_dir, one for all worktrees; its repo is its own, so a test goes there"
  }.freeze

  bundles = Dir[File.join(Samagotchi::Testing::Bundle::SHIPPED_DIR, "*", "manifest.yml")].map { |path| File.dirname(path) }.sort
  savers = bundles.select do |dir|
    code = Dir[File.join(dir, "**", "*.rb")].reject { |path| path.start_with?(File.join(dir, "spec/")) }
    code.any? { |path| File.read(path).include?("data_dir") }
  end

  savers.each do |dir|
    name = File.basename(dir)
    it "#{name} tests its data dir with worktrees, or says here why not" do
      tested = Dir[File.join(dir, "spec", "**", "*_spec.rb")].any? { |path| File.read(path).include?("sandbox.worktrees") }
      expect(tested ^ reasons.key?(name))
        .to be(true), tested ? "drop its reason here: it has the test now" : "use sandbox.worktrees in its spec, or add its reason here"
    end
  end

  it "lists only bundles that use their data dir" do
    expect(savers.map { |dir| File.basename(dir) }).to include("mcp", "slow-commands", "knowledge", *reasons.keys)
  end
end
