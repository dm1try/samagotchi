# frozen_string_literal: true

require "samagotchi/testing/rspec"
require "yaml"

# The coordinator plugin (lib/samagotchi/bundles/coordinator) on its own,
# through the bundle test kit.
RSpec.describe "The coordinator plugin", :bundle do
  let(:dir) { File.expand_path("..", __dir__) }
  let(:session_id) { "aaaabbbb-1111-2222-3333-444455556666" }
  # The plugin as chi loads it, for this session.
  let(:bundle) do
    load_bundle(dir, host: { session_id: session_id, declared_tools: %w[execute delegate] }).tap do |b|
      b.sessions.on(:children) { |all:| children }
      b.sessions.on(:stop) do |id|
        raise Samagotchi::Plugin::Sessions::Error, @stop_error if @stop_error

        "#{id}-full-id"
      end
      b.sessions.on(:send) do |id, _text, delivery:|
        raise Samagotchi::Plugin::Sessions::Error, @send_error if @send_error

        id
      end
    end
  end
  # What ctx.sessions.children answers.
  let(:children) { [] }
  # The refusal ctx.sessions.send raises for a session a one-turn run holds, in chi's current words (a
  # bundle spec reaches no internal constant: Testing::Boundary).
  let(:busy) do
    "session aaaabbbb is in use by a one-turn chi --non-interactive run or an older chi's terminal, which takes no messages from others"
  end

  def run(name, args = "") = bundle.command("#{name} #{args}")

  def cards = bundle.cards

  # What ctx.sessions.send took: [id, text] (nothing while sends fail).
  def sent = @send_error ? [] : bundle.sessions.calls_to(:send).map(&:args)

  def children_asked = bundle.sessions.calls_to(:children).map { |call| call.options[:all] }

  def child(short, state, **fields)
    { id: "#{short}-full", short_id: short, title: "task of #{short}", state: state, waiting: nil, live: true,
      delegate: true, cwd: "/work/app-#{short}", branch: nil, last_reply: nil, last_reply_at: nil, reported: false,
      updated_at: "2026-10-06T10:00:00.000+02:00", archived: false }.merge(fields)
  end

  it "registers /children and /coordinate as anytime commands" do
    expect(bundle.bundle_commands.to_h { |entry| [entry.name, entry.anytime] }).to eq("/children" => true, "/coordinate" => true)
  end

  # chi update lands the bundle's guardrail rule (guardrails/merge.yml) under a
  # live worker on an older chi. If the bundle then needed a newer chi, these
  # would be its first-ever too-new rules, a required load failure, and that
  # worker would deny every call until it restarts.
  describe "its rule under a worker on an older chi" do
    let(:manifest) { YAML.safe_load_file(File.join(dir, "manifest.yml")) }

    it "carries no requires_chi_next" do
      expect(manifest).not_to have_key("requires_chi_next")
    end

    it "is met by chi 0.147.0" do
      expect(Gem::Requirement.new(manifest["requires_chi"])).to be_satisfied_by(Gem::Version.new("0.147.0"))
    end
  end

  describe "/children" do
    it "shows a card, one line per child, with Refresh and a Stop per running or waiting child; no text of its own" do
      children.replace([
        child("ab12cd34", "running", branch: "fix/flaky", title: "fix the flaky spec in spec/foo_spec.rb"),
        child("9a8b7c6d", "done", branch: "feat/x", last_reply: "All 12 specs pass; changed two files", reported: true),
        child("77aa66bb", "waiting", waiting: "approval"),
        child("55443322", "idle", last_reply: "half done", delegate: false),
        child("11223344", "failed", title: "")
      ])

      expect(run("/children")).to be_nil

      card = cards.last
      expect(card).to include(id: "children", title: "children of aaaabbbb (5)", level: :info)
      expect(card[:body]).to eq(<<~BODY.chomp)
        - `ab12cd34` · running · fix/flaky · "fix the flaky spec in spec/foo_spec.rb"
        - `9a8b7c6d` · done · feat/x · reported · "All 12 specs pass; changed two files"
        - `77aa66bb` · waiting (approval) · open it: chi --attach 77aa66bb
        - `55443322` · idle · fork · not reported yet · "half done"
        - `11223344` · failed
      BODY
      expect(card[:actions]).to eq([{ label: "Refresh", command: "/children" },
                                    { label: "Stop ab12cd34", command: "/children stop ab12cd34" },
                                    { label: "Stop 77aa66bb", command: "/children stop 77aa66bb" }])
      expect(children_asked).to eq([false])
    end

    it "says no children, and offers only Refresh" do
      run("/children")
      expect(cards.last).to include(title: "children of aaaabbbb", body: "no children",
                                    actions: [{ label: "Refresh", command: "/children" }])
    end

    it "with all lists archived children too, and Refresh keeps all" do
      children.replace([child("ab12cd34", "idle", archived: true)])
      run("/children", "all")

      expect(children_asked).to eq([true])
      expect(cards.last[:body]).to eq("- `ab12cd34` · idle · archived · \"task of ab12cd34\"")
      expect(cards.last[:actions].first).to eq(label: "Refresh", command: "/children all")
    end

    it "offers at most 5 Stops (a card takes 6 actions) and cuts a long reply" do
      children.replace((1..7).map { |n| child("0000000#{n}", "running") })
      children << child("deadbeef", "done", last_reply: "x" * 200)
      run("/children")

      expect(cards.last[:actions].size).to eq(6)
      expect(cards.last[:body].lines.last).to eq("- `deadbeef` · done · not reported yet · \"#{"x" * 79}…\"")
    end

    it "stop stops the child and shows the card again with a note" do
      children.replace([child("ab12cd34", "stopped")])

      expect(run("/children", "stop ab12cd34")).to be_nil

      expect(bundle.sessions.calls_to(:stop).map(&:args)).to eq([["ab12cd34"]])
      expect(cards.last[:id]).to eq("children")
      expect(cards.last[:body]).to start_with("stopped ab12cd34\n\n- `ab12cd34` · stopped")
    end

    it "names the schedule the stop leaves waiting, before it stops" do
      children.replace([child("ab12cd34", "stopped")])
      bundle.sessions.on(:waiting_schedules) do |id|
        expect(id).to eq("ab12cd34")

        [{ id: "deadbeef12345678", title: "reflect samagotchi" }, { id: "cafebabe98765432", title: nil }]
      end

      expect(run("/children", "stop ab12cd34")).to be_nil

      expect(bundle.sessions.calls_to(:waiting_schedules).map { |call| call.args }).to eq([["ab12cd34"]])
      expect(bundle.sessions.calls_to(:stop).map(&:args)).to eq([["ab12cd34"]])
      expect(cards.last[:id]).to eq("children")
      expect(cards.last[:body])
        .to start_with("stopped ab12cd34 · schedule \"reflect samagotchi\", cafebabe now waits on it\n\n- `ab12cd34` · stopped")
    end

    it "names the schedule read order before the stop, and shows the card without a note when none waits" do
      children.replace([child("ab12cd34", "stopped")])
      calls = []
      bundle.sessions.on(:waiting_schedules) do |_id|
        calls << :waiting
        []
      end
      bundle.sessions.on(:stop) do |id|
        calls << :stop

        "#{id}-full-id"
      end

      expect(run("/children", "stop ab12cd34")).to be_nil

      expect(calls).to eq(%i[waiting stop])
      expect(cards.last[:body]).to start_with("stopped ab12cd34\n\n- `ab12cd34` · stopped")
    end

    it "names no schedule on a chi without the call, and still stops the child" do
      children.replace([child("ab12cd34", "stopped")])
      allow(bundle.sessions).to receive(:respond_to?).and_call_original
      allow(bundle.sessions).to receive(:respond_to?).with(:waiting_schedules).and_return(false)

      expect(run("/children", "stop ab12cd34")).to be_nil

      expect(bundle.sessions.calls_to(:stop).map(&:args)).to eq([["ab12cd34"]])
      expect(cards.last[:body]).to start_with("stopped ab12cd34\n\n- `ab12cd34` · stopped")
    end

    it "stop says why it couldn't, and shows no card" do
      @stop_error = "session 12345678 is not a child of this session"

      expect(run("/children", "stop 12345678")).to eq("/children stop: session 12345678 is not a child of this session")
      expect(cards).to be_empty
    end

    it "gives the usage for anything else" do
      expect(run("/children", "stop")).to eq("usage: /children [all] | /children stop <id>")
      expect(run("/children", "everything")).to eq("usage: /children [all] | /children stop <id>")
      expect(run("/children", "all extra")).to eq("usage: /children [all] | /children stop <id>")
    end
  end

  describe "/coordinate" do
    it "asks the model in this session to follow the skill for the goal" do
      expect(run("/coordinate", "add two small features")).to eq("asked chi to coordinate it; a running turn gets it at its next step")
      expect(sent).to eq([[session_id, "Read the skill_coordinator memory and follow it for this goal:\n\nadd two small features"]])
    end

    it "shows the request to send yourself where the session takes no messages (a one-turn run)" do
      @send_error = busy

      expect(run("/coordinate", "do x")).to eq(
        "/coordinate: #{busy}. Send this yourself:\n\n" \
        "Read the skill_coordinator memory and follow it for this goal:\n\ndo x"
      )
    end

    it "warns about nothing and checks nothing at load, without the guardrails bundle in auto mode (chi asks a child itself)" do
      expect(run("/coordinate", "do x")).to eq("asked chi to coordinate it; a running turn gets it at its next step")
      expect(bundle.inits).to be_empty
    end

    it "declares the coordinator toolkit (lean and the tools that run children) and coding (child and pi's plain lines)" do
      expect(bundle.toolkits.map { |kit| [kit.name, kit.base, kit.add, kit.remove, kit.prompt] }).to eq([["coordinator", "lean", %w[delegate delegate_result list_sessions send_note knowledge_add knowledge_list knowledge_remove claude_send codex_send], [], nil],
                                                                                                         ["coding", "child", [], [], "- Be concise in your responses\n- Show file paths clearly when working with files"]])
    end

    # claude-peer's and codex-peer's own specs check that a kit with this add declares their tool.
    it "declares the tools that run children, and names claude_send and codex_send nowhere while no bundle has them" do
      kit = bundle.toolkit_tools("coordinator")
      expect(kit.declared).to include("delegate", "delegate_result", "list_sessions", "send_note")
      expect(kit.declared + kit.left_out).not_to include("claude_send", "codex_send")
    end

    it "puts the session on the coordinator toolkit before it asks the model" do
      expect(run("/coordinate", "do x")).to eq("asked chi to coordinate it; a running turn gets it at its next step")
      expect(bundle.toolkit_uses).to eq(["coordinator"])
      expect(bundle.ctx.toolkit).to eq("coordinator")
      run("/coordinate", "end")
      expect(bundle.toolkit_uses).to eq(["coordinator"])
    end

    it "says to run /toolkit coordinator when chi refused and the session doesn't declare delegate, and still asks" do
      bundle.set(toolkit_staged: false)
      # A kit on full declares delegate whatever its name.
      bundle.set(toolkit: "mine")
      expect(run("/coordinate", "do x")).to eq("asked chi to coordinate it; a running turn gets it at its next step")
      # full -delegate doesn't.
      bundle.set(toolkit: "full", declared_tools: %w[execute])
      expect(run("/coordinate", "do y")).to start_with("This session's toolkit (full) doesn't declare delegate")
      bundle.set(toolkit: "lean")
      expect(run("/coordinate", "do y")).to eq(
        "This session's toolkit (lean) doesn't declare delegate: run /toolkit coordinator to give it the coordinator's tools.\n" \
        "asked chi to coordinate it; a running turn gets it at its next step"
      )
      expect(sent.size).to eq(3)
    end

    it "needs a goal" do
      expect(run("/coordinate")).to start_with("usage: /coordinate <goal>")
      expect(sent).to be_empty
    end
  end

  describe "/coordinate resume" do
    # The session's checkout: its project memories are the sandbox's.
    before { bundle.set(cwd: sandbox.work_dir) }

    def handoff(name, description, file: true)
      path = sandbox.write_memory(name, "# #{name}\n", scope: "project", description: description, cwd: sandbox.work_dir)
      File.delete(path) unless file
    end

    it "asks the model to resume the one open handoff, skipping DONE ones, other memories and lines without a file" do
      handoff("handoff_calc-v2", "OPEN coordinator handoff calc-v2 (session aaaabbbb): 1/2 merged")
      handoff("handoff_old", "DONE: all merged")
      handoff("handoff_gone", "OPEN coordinator handoff gone", file: false)
      handoff("notes", "OPEN notes")

      expect(run("/coordinate", "resume")).to eq("asked chi to resume handoff_calc-v2; a running turn gets it at its next step")
      expect(sent).to eq([[session_id, "Read the skill_coordinator memory and resume the coordinator handoff " \
                                               "handoff_calc-v2: follow the skill's Resume (step 0) before anything else."]])
    end

    it "shows a card with one Resume per open handoff when there are several, and resumes the one picked" do
      handoff("handoff_a", "OPEN coordinator handoff a: 0/2 merged")
      handoff("handoff_b", nil)

      expect(run("/coordinate", "resume")).to be_nil
      expect(cards.last).to include(id: "coordinate-resume", title: "open handoffs (2)",
                                    body: "- handoff_a — OPEN coordinator handoff a: 0/2 merged\n- handoff_b")
      expect(cards.last[:actions]).to eq([{ label: "Resume a", command: "/coordinate resume handoff_a" },
                                          { label: "Resume b", command: "/coordinate resume handoff_b" }])
      expect(sent).to be_empty

      expect(run("/coordinate", "resume b")).to eq("asked chi to resume handoff_b; a running turn gets it at its next step")
    end

    it "says when none is open, or the one named isn't" do
      expect(run("/coordinate", "resume")).to eq("no open coordinator handoff (handoff_* memory) in this project")
      handoff("handoff_done", "DONE: merged")
      expect(run("/coordinate", "resume")).to eq("no open coordinator handoff (handoff_* memory) in this project")
      handoff("handoff_a", "OPEN a")
      expect(run("/coordinate", "resume handoff_done"))
        .to eq("/coordinate resume: no open handoff handoff_done in this project (open: handoff_a)")
      expect(sent).to be_empty
    end

    it "takes \"resume\" with more words as a goal" do
      run("/coordinate", "resume the old work on payments")
      expect(sent.last.last).to eq("Read the skill_coordinator memory and follow it for this goal:\n\nresume the old work on payments")
    end
  end

  it "refuses \"review\" and \"review NAME\" (an old card's action) with one line, sending nothing; more words are a goal" do
    expect(run("/coordinate", "review")).to start_with("/coordinate review is gone (coordinator 0.9.0)")
    expect(run("/coordinate", "review handoff_a")).to start_with("/coordinate review is gone (coordinator 0.9.0)")
    expect(sent).to be_empty
    run("/coordinate", "review the payment specs")
    expect(sent.last.last).to end_with("review the payment specs")
  end

  describe "/coordinate end" do
    it "asks the model in this session to follow the skill's End of day, reading no memories itself" do
      expect(bundle.plugin).not_to receive(:open_handoffs)

      expect(run("/coordinate", "end")).to eq("asked chi to end the day; a running turn gets it at its next step")
      expect(sent).to eq([[session_id, "Read the skill_coordinator memory and follow its End of day now: " \
                                               "bring your handoff up to date and give me the end-of-day report."]])
    end

    it "shows the request to send yourself where the session takes no messages (a one-turn run)" do
      @send_error = busy

      expect(run("/coordinate", "end")).to start_with("/coordinate: #{busy}. ")
        .and end_with("Send this yourself:\n\nRead the skill_coordinator memory and follow its End of day now: " \
                      "bring your handoff up to date and give me the end-of-day report.")
    end

    it "takes \"end\" with more words as a goal, and names end in the usage" do
      run("/coordinate", "end the flaky specs")
      expect(sent.last.last).to eq("Read the skill_coordinator memory and follow it for this goal:\n\nend the flaky specs")
      run("/coordinate", "end today")
      expect(sent.last.last).to eq("Read the skill_coordinator memory and follow it for this goal:\n\nend today")
      expect(run("/coordinate")).to include("/coordinate end")
    end
  end

  describe "the bundle" do
    let(:manifest) { bundle.manifest }

    it "ships the skill with its index description, and its plugin" do
      expect(manifest.files.keys).to eq(["skill_coordinator.md"])
      expect(manifest.file_descriptions["skill_coordinator.md"]).to start_with("Coordinate parallel work")
      expect(manifest.plugin[:file]).to eq("plugin.rb")
    end

    it "keeps the skill's merge step: repo merge rule, outward steps, never push" do
      raw_skill = File.read(File.join(dir, "skill_coordinator.md"))
      expect(raw_skill).to start_with("# Skill: coordinator\n")
      skill = raw_skill.gsub(/\s+/, " ")
      expect(skill).to include("ask_user_question", "git merge-base --is-ancestor <branch> <default>", "git branch --show-current",
                               "## The repo's own rules", "the repo's merge command", "## Outward steps",
                               "Never push unless asked", "Children never merge", "never `-D`",
                               "Work only in <absolute worktree path>", "Don't call delegate_result")
      expect(skill).not_to include("--ff-only")
      expect(skill).not_to include("daily-review")
    end

    it "checks whether a branch is in the default one way everywhere, a squash merge too" do
      skill = File.read(File.join(dir, "skill_coordinator.md")).gsub(/\s+/, " ")
      expect(skill).to include("## Already merged?", "`git merge-tree --write-tree <default> <branch>`", "`git rev-parse '<default>^{tree}'`")
      expect(skill.scan("--is-ancestor <branch> <default>").size).to eq(1)
      expect(skill.scan("\"Already merged?\"").size).to eq(3)
    end

    it "keeps the skill's two merge paths: A only when every check holds, B for anything else, a decline never retried" do
      skill = File.read(File.join(dir, "skill_coordinator.md")).gsub(/\s+/, " ")
      expect(skill).to include("`chi guardrails rule git-merge` printed exactly `asks`", "THIS session verified the branch",
                               "you read the branch's whole diff in this session (`git diff <default>...<branch>`), not only --stat",
                               "a diff too long to read in one go is a doubt, take B",
                               "a verdict read from the handoff doesn't count", "the user said nothing to hold this branch",
                               "as a command of its own, nothing chained", "B, anything else",
                               "a child naming none: say so, its branch goes through 6B",
                               "your step 4 verdict is exactly \"done and verified\" (not \"done with doubts\", not \"failed\")",
                               "If a merge comes back \"The user declined\": save that, don't retry, don't ask again",
                               "means here: report it and leave the branch; the user can say otherwise",
                               "chi's card comes up on the merge too: declining there is a no",
                               "\"No one to approve\", cancelled, stopped) is no answer", "or go to step 6.")
      expect(skill).not_to include("ready to merge.", "asked as always")
      # A linear reader meets the checked-out branch check before either path.
      expect(skill.index("`git branch --show-current` must print <default>")).to be < skill.index("A (no question from you)")
    end

    it "keeps the handoff memory: status in a descriptive description, resume reads the body, saves first, removes when done" do
      skill = File.read(File.join(dir, "skill_coordinator.md")).gsub(/\s+/, " ")
      expect(skill).to include("handoff_<epic-slug>", "never what to do", "description only (no content)",
                               "memory_read the handoff", "list_sessions", "not listed is not proof a child is gone",
                               "save the answer in the handoff before you act on it",
                               "git merge-base --is-ancestor <default> <branch>", "status --short --ignored", "never `rm -rf`",
                               "\"DONE: …\"", "remove: true", "don't write or edit any handoff_* memory")
    end

    it "keeps the end of day: the handoff up to date and still OPEN, a short report, nothing started or merged" do
      skill = File.read(File.join(dir, "skill_coordinator.md")).gsub(/\s+/, " ")
      expect(skill).to include("## End of day", "`/coordinate end`", "still \"OPEN …\" unless every task is done",
                               "step 8", "next time: `/coordinate resume <epic-slug>`",
                               "each child still open", "session id, branch and worktree path",
                               "Don't start, merge, stop or clean up anything here")
    end
  end
end
