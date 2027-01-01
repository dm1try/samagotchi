# frozen_string_literal: true

require "tmpdir"
require "spec_helper"
require "samagotchi/relay"
require "samagotchi/session"
require "samagotchi/guardrails/parent_policy"

RSpec.describe Samagotchi::Relay do
  let(:tmpdir) { Dir.mktmpdir("relay") }
  let(:child) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: "/w", parent_id: "p" * 36).tap do |s|
      s.last_prompt = "fix the flaky spec in spec/foo_spec.rb and run it until it passes ten times in a row please"
      s.save(state_dir: tmpdir)
    end
  end
  let(:short) { child.id[0, 8] }
  let(:pending) do
    { id: "q-1", status: "pending", kind: "approval", multi_select: false, allow_freeform: true,
      header: "Approve tool call?",
      question: "execute: git push origin main\n  in /w (repo w, branch main)\n  why: publishes (rule git-push, bundle guardrails)",
      options: ["Allow once", "Allow this call for the session", "Allow this call in this repo", "Deny"],
      approval: { tool: "execute", command: "git push origin main", rule: "git-push", source: "bundle guardrails",
                  scopes: %w[once session repo], preview: { added: 1, removed: 0, diff: "+x" } } }
  end

  after { FileUtils.rm_rf(tmpdir) }

  # A question as Session.load gives it back: a PendingQuestion, nested
  # keys strings.
  def as_saved(hash) = Samagotchi::PendingQuestion.from_file(JSON.parse(JSON.generate(hash)))

  # The card's fields as the parent's pending question.
  def as_pending(card) = Samagotchi::PendingQuestion.new(**card)

  it "reopens the child's approval with the same facts, the delegate named above its text" do
    card = described_class.card(child, as_saved(pending), relay_id: "r-1")

    expect(card[:kind]).to eq("approval")
    expect(card[:approval]).to eq(pending[:approval])
    expect(card[:approval][:preview]).to eq(added: 1, removed: 0, diff: "+x")
    expect(card[:header]).to eq("Approve delegate #{short}'s tool call?")
    expect(card[:question]).to eq(
      "delegate #{short} (\"fix the flaky spec in spec/foo_spec.rb and run it until it passes ten times in …\") asks:\n  " \
      "execute: git push origin main\n    in /w (repo w, branch main)\n    why: publishes (rule git-push, bundle guardrails)"
    )
    expect(card[:relay]).to include(id: "r-1", child_id: child.id, child_short: short, child_question_id: "q-1",
                                    chain: [short], more: 0)
    expect(card[:relay][:task]).to start_with("fix the flaky spec")
    expect(card).to include(multi_select: false, allow_freeform: true)
  end

  it "closes an approval's card after the child's limit or the parent's turn's, the shorter; a hook's never" do
    closes = ->(own, minutes, **fields) { described_class.card(child, as_saved(pending.merge(closes_after: own, **fields)), relay_id: "r-1", minutes: minutes)[:closes_after] }
    expect([closes.call(nil, 30), closes.call(5, 30), closes.call(30, 5), closes.call(5, nil), closes.call(nil, nil)]).to eq([30, 5, 5, 5, nil])
    expect(closes.call(nil, 30, kind: "hook", approval: nil)).to be_nil
    expect(described_class.card(child, as_saved(pending), relay_id: "r-1")).not_to have_key(:closes_after)
  end

  it "says when the question stays open on the child after the card's own limit, also down a chain" do
    relay = ->(own, minutes, inner = nil) { described_class.card(child, as_saved(pending.merge(closes_after: own, relay: inner).compact), relay_id: "r-1", minutes: minutes)[:relay] }
    expect([relay.call(nil, 30), relay.call(45, 30), relay.call(30, 30, { chain: ["cd34"], outlives_card: true })]).to all(include(outlives_card: true))
    [relay.call(30, 30), relay.call(5, 30), relay.call(30, nil), relay.call(nil, nil), relay.call(30, 30, { chain: ["cd34"] })]
      .each { |one| expect(one).not_to have_key(:outlives_card) }
  end

  it "keeps what a file ask's session option covers, and says whose session" do
    file_ask = pending.merge(options: ["Allow once", "Allow edits to a.rb for the session", "Allow this call in this repo", "Deny"])
    card = described_class.card(child, as_saved(file_ask), relay_id: "r-1")
    expect(card[:options][1]).to eq("Allow edits to a.rb for delegate #{short}'s session")
  end

  it "relabels the session scope for the child's session, by index; once, repo and Deny keep theirs" do
    card = described_class.card(child, as_saved(pending), relay_id: "r-1")
    expect(card[:options]).to eq(["Allow once", "Allow this call for delegate #{short}'s session",
                                  "Allow this call in this repo", "Deny"])
    # ParentPolicy reads it as it reads the child's: index 0 is once, the last denies.
    once = Samagotchi::Guardrails::ParentPolicy.strategy("soft")
    off = Samagotchi::Guardrails::ParentPolicy.strategy("standard")
    expect(Samagotchi::Guardrails::ParentPolicy.refusal(as_pending(card), [0], strategy: once)).to be_nil
    expect(Samagotchi::Guardrails::ParentPolicy.refusal(as_pending(card), [1], strategy: once)).to eq(:permit_wide)
    expect(Samagotchi::Guardrails::ParentPolicy.refusal(as_pending(card), [3], strategy: off)).to be_nil
  end

  it "keeps the child's effects in option order, and its user_only" do
    tagged = pending.merge(effects: %w[permit permit_wide permit_wide deny], user_only: true)
    card = described_class.card(child, as_saved(tagged), relay_id: "r-1")
    expect(card).to include(effects: %w[permit permit_wide permit_wide deny], user_only: true)
    expect(described_class.card(child, as_saved(pending), relay_id: "r-1").keys).not_to include(:effects, :user_only)
  end

  it "stays protected when the child's call writes chi's config" do
    config = pending.merge(approval: pending[:approval].merge(rule: "chi-config"))
    card = described_class.card(child, as_saved(config), relay_id: "r-1")
    expect(Samagotchi::Guardrails::ParentApprovals.protected?(as_pending(card))).to be(true)
    once = Samagotchi::Guardrails::ParentPolicy.strategy("soft")
    expect(Samagotchi::Guardrails::ParentPolicy.refusal(as_pending(card), [0], strategy: once)).to eq(:user_only)
  end

  it "lets the parent add a reason unless the child's question said no (an unset allow_freeform reads as true)" do
    expect(described_class.card(child, as_saved(pending.except(:allow_freeform)), relay_id: "r")[:allow_freeform]).to be(true)
    expect(described_class.card(child, as_saved(pending.merge(allow_freeform: false)), relay_id: "r")[:allow_freeform]).to be(false)
  end

  it "says how many more delegates wait" do
    expect(described_class.card(child, as_saved(pending), relay_id: "r", more: 1)[:header]).to end_with("(+1 more delegate waiting)")
    expect(described_class.card(child, as_saved(pending), relay_id: "r", more: 2)[:header]).to end_with("(+2 more delegates waiting)")
  end

  it "relays a relay card one hop further: the chain grows, the grandchild's own text and task stay" do
    grandchild_card = described_class.card(child, as_saved(pending), relay_id: "r-1")
    middle = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: "/w").tap do |s|
      s.last_prompt = "the middle task"
    end
    from_middle = as_saved(grandchild_card.merge(id: "q-2", status: "pending"))
    card = described_class.card(middle, from_middle, relay_id: "r-2")

    m = middle.id[0, 8]
    expect(card[:relay]).to include(chain: [short, m], child_id: middle.id, child_question_id: "q-2")
    expect(card[:question]).to start_with("delegate #{m} → #{short} (\"fix the flaky spec")
    expect(card[:question]).to include("\n  execute: git push origin main\n")
    expect(card[:options][1]).to eq("Allow this call for delegate #{m} → #{short}'s session")
    expect(card[:approval]).to eq(pending[:approval])
  end

  # P4: a delegate's hook question its parent can't usefully answer.
  describe "a hook's question" do
    let(:hook) do
      { id: "h-1", status: "pending", kind: "hook", hook: "cost-cap", header: "Cost cap", multi_select: false,
        allow_freeform: false, question: "This session spent $5.00 of its $5.00 cap.", options: %w[Continue Stop],
        effects: %w[spend deny] }
    end

    it "keeps its kind, options and effects, carries no approval facts, and names the delegate" do
      card = described_class.card(child, as_saved(hook), relay_id: "r-2", more: 1)

      expect(card[:kind]).to eq("hook")
      expect(card[:hook]).to eq("cost-cap")
      expect(card).not_to have_key(:approval)
      expect(card[:options]).to eq(%w[Continue Stop])
      expect(card[:effects]).to eq(%w[spend deny])
      expect(card[:header]).to eq("delegate #{short} asks: Cost cap (+1 more delegate waiting)")
      expect(card[:question]).to start_with("delegate #{short} (")
      expect(card[:question]).to end_with("asks:\n  This session spent $5.00 of its $5.00 cap.")
      expect(card[:relay]).to include(child_id: child.id, child_question_id: "h-1")
    end

    it "is judged by the parent policy as the child's own question is" do
      policy = Samagotchi::Guardrails::ParentPolicy
      own = as_saved(hook)
      relayed = as_pending(described_class.card(child, own, relay_id: "r-2"))
      expect(Samagotchi::Guardrails::ParentApprovals.approval?(relayed)).to be(false)
      %w[hard standard soft].each do |level|
        strategy = policy.strategy(level)
        expect(policy.allowed_options(relayed, strategy: strategy)).to eq(policy.allowed_options(own, strategy: strategy))
      end
      expect(policy.effects_of(relayed)).to eq(policy.effects_of(own))
      expect(policy.user_only?(relayed)).to be(false)
    end
  end
end
