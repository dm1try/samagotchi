# frozen_string_literal: true

require "samagotchi/turn_context"
require "samagotchi/guardrails"
require "samagotchi/hooks"
require "samagotchi/cancellation_controller"

RSpec.describe Samagotchi::Guardrails::Gate do
  let(:hooks) { Samagotchi::Hooks::Registry.new }
  let(:gate) { described_class.new(hooks: hooks) }
  let(:call) { { name: "execute", content: "ls" } }

  def evaluate = gate.evaluate(call, context: Samagotchi::TurnContext.none, iteration: 1, params: 'command="ls"')

  it "allows the call when no hook votes" do
    verdict = evaluate
    expect(verdict).to be_allow
    expect(verdict.call).to eq(call)
  end

  it "denies with the hook's reason" do
    hooks.register(:before_tool_call) { |e| e[:blocked] = true; e[:block_reason] = "nope" }
    verdict = evaluate
    expect(verdict).to be_deny
    expect(verdict.reason).to eq("nope")
  end

  it "returns the call a hook replaced" do
    hooks.register(:before_tool_call) { |e| e[:call] = { name: "execute", content: "pwd" } }
    expect(evaluate.call).to eq({ name: "execute", content: "pwd" })
  end

  it "denies at once, without asking the hooks, once the call's turn was cancelled" do
    asked = false
    hooks.register(:before_tool_call) { |_e| asked = true }
    controller = Samagotchi::CancellationController.new
    controller.cancel!(:stop)
    verdict = gate.evaluate(call, context: Samagotchi::TurnContext.none(controller: controller), iteration: 1, params: "")
    expect(verdict).to be_deny
    expect(verdict.deny_text).to start_with("denied by guardrail (core): the turn was stopped.")
    expect(asked).to be(false)
  end

  it "has the hooks vote on a given verdict, a deny already in it shown as blocked" do
    seen = nil
    hooks.register(:before_tool_call) { |e| seen = e.slice(:blocked, :block_reason) }
    given = Samagotchi::Guardrails::Verdict.new(call: { name: "other" }).deny!("earlier")
    verdict = gate.evaluate(call, context: Samagotchi::TurnContext.none, iteration: 1, params: "", verdict: given)
    expect(verdict).to be(given)
    expect(verdict.call).to eq(call)
    expect(seen).to eq(blocked: true, block_reason: "earlier")
  end

  it "allows when there is no registry" do
    expect(described_class.new.evaluate(call, context: Samagotchi::TurnContext.none, iteration: 1, params: "")).to be_allow
  end

  it "does not change the caller's call hash" do
    hooks.register(:before_tool_call) { |e| e[:call][:content] = "pwd" }
    evaluate
    expect(call[:content]).to eq("ls")
  end

  # Either way the tool would otherwise run with no yes from the user.
  it "denies an ask whose approver raises, or returns with no answer" do
    { ->(*) { raise IOError, "stream closed" } => "The approval failed (IOError: stream closed).",
      ->(*) {} => "No one to approve it." }.each do |approver, note|
      verdict = Samagotchi::Guardrails::Verdict.new(call: call).ask!("needs a yes", rule: "r1")
      described_class.new(hooks: hooks, approver: approver).settle_ask(verdict, context: Samagotchi::TurnContext.none)
      expect(verdict).to be_deny, note
      expect(verdict.deny_text).to include(note)
    end
  end

  describe "votes" do
    it "keeps the strictest vote: deny beats a later ask" do
      hooks.register(:before_tool_call) { |e| e[:guardrail].deny!("no") }
      hooks.register(:before_tool_call) { |e| e[:guardrail].ask!("maybe") }
      verdict = evaluate
      expect(verdict.decision).to eq(:deny)
      expect(verdict.reason).to eq("no")
    end

    it "lets a deny override an earlier ask" do
      hooks.register(:before_tool_call) { |e| e[:guardrail].ask!("maybe", scopes: %w[once]) }
      hooks.register(:before_tool_call) { |e| e[:guardrail].deny!("no", rule: "r1") }
      verdict = evaluate
      expect([verdict.decision, verdict.reason, verdict.rule]).to eq([:deny, "no", "r1"])
    end

    it "keeps the first of two equal votes" do
      hooks.register(:before_tool_call) { |e| e[:guardrail].ask!("first") }
      hooks.register(:before_tool_call) { |e| e[:guardrail].ask!("second") }
      expect(evaluate.reason).to eq("first")
    end

    it "carries the ask's scopes" do
      hooks.register(:before_tool_call) { |e| e[:guardrail].ask!("maybe", scopes: %w[once session]) }
      expect(evaluate.scopes).to eq(%w[once session])
    end

    it "folds the legacy flag in after each hook, as a legacy deny" do
      hooks.register(:before_tool_call) { |e| e[:blocked] = true; e[:block_reason] = "old" }
      hooks.register(:before_tool_call) { |e| e[:blocked] = false }
      verdict = evaluate
      expect(verdict).to be_deny
      expect(verdict).to be_legacy
      expect(verdict.reason).to eq("old")
    end

    it "counts a fail_closed bundle hook that raises as a deny" do
      raising = Samagotchi::Hooks.wrap(label: "guardrail g.rb (bundle b)", event: :before_tool_call, policy: :deny) { raise "boom" }
      hooks.register_bundle("b", :before_tool_call, hook_name: "g.rb", &raising)
      hooks.register(:before_tool_call) { |e| e[:blocked] = false }
      expect(evaluate).to be_deny
    end
  end
end

RSpec.describe Samagotchi::Guardrails::Gate, "context and targets" do
  let(:hooks) { Samagotchi::Hooks::Registry.new }
  let(:context) { Samagotchi::Guardrails::Context.new(cwd: "/tmp", session_id: "s1", interface: :worker) }
  let(:gate) { described_class.new(hooks: hooks, context_for: ->(_turn) { context }) }

  it "gives hooks the context and the call's targets" do
    seen = nil
    hooks.register(:before_tool_call) { |e| seen = e.slice(:context, :targets) }
    gate.evaluate({ name: "execute", content: "ls", cwd: "sub" }, context: Samagotchi::TurnContext.none, iteration: 1, params: "")
    expect(seen[:context]).to include(cwd: "/tmp", session_id: "s1", interface: :worker)
    expect(seen[:targets]).to include(command: "ls", cwd: "/tmp/sub")
  end

  it "rebuilds the targets from a replaced call" do
    hooks.register(:before_tool_call) { |e| e[:call] = { name: "execute", content: "pwd" } }
    verdict = gate.evaluate({ name: "execute", content: "ls" }, context: Samagotchi::TurnContext.none, iteration: 1, params: "")
    expect(verdict.targets.command).to eq("pwd")
    expect(verdict.context).to be(context)
  end
end
