# frozen_string_literal: true

require "samagotchi/testing/rspec"
require "fileutils"
require "tmpdir"

# The coordinator bundle's git-merge rule (guardrails/merge.yml), through the
# bundle test kit's real Gate: what it asks about and what it leaves alone.
RSpec.describe "The coordinator bundle's git-merge rule", :bundle do
  let(:bundle) { load_bundle(File.expand_path("..", __dir__)) }
  let(:repo) { File.realpath(Dir.mktmpdir("merge-rule")).tap { |d| system("git", "-C", d, "init", "-q") } }

  after { FileUtils.rm_rf(repo) }

  def verdict(command) = bundle.tool_call({ name: "execute", content: command }, cwd: repo)

  %w[auto strict].each do |mode|
    it "asks in mode #{mode}, naming the rule, with once and the rule's own grant" do
      sandbox.config("guardrails" => { "mode" => mode })
      v = verdict("git merge --ff-only feat/x")
      expect([v.decision, v.rule, v.source, v.scopes]).to eq([:ask, "git-merge", "bundle coordinator", %w[once rule]])
      expect(v.reason).to include("covers every later merge in this repo")
    end
  end

  ["git merge x", "git merge", "cd a && git merge x", "git -C ../a merge x", "git --git-dir=/a/.git merge x", "git -c a=b merge x",
   "sh -c 'git merge x'", "git merge --abort && git merge y", "git merge x; echo done", "git merge x | tee /tmp/o", "(git merge x)",
   'git merge --ff-only x -m "stop --abort now"', "git merge x # --continue", "git merge --no-ff x --quit-note"].each do |command|
    it("asks for: #{command}") { expect(verdict(command)).to be_ask }
  end

  ["git merge-base --is-ancestor main x", "git merge-tree a b", "git merge-file a b c", "git mergetool", "git merge --abort", "git merge --continue",
   "git merge --quit", "git pull", "rg 'git merge x'", "git log --grep merge", "git log --oneline -3 main", "chi guardrails rule git-merge",
   "git worktree add ../git-merge -b feat/git-merge"].each do |command|
    it("stays silent for: #{command}") { expect(verdict(command)).to be_allow }
  end
end
