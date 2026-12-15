# frozen_string_literal: true

require "spec_helper"
require "samagotchi/testing/rspec"

# spec/fixtures/conversation_tidy_bundle: the plugin docs/plugins.md
# ("Editing what the model is sent") shows, on the kit's ctx.conversation:
# a public-API-only bundle that masks a key in the user's message (asked
# first) and drops big tool outputs between turns, and takes its edit back.
RSpec.describe "The conversation-tidy bundle", :bundle do
  let(:dir) { File.expand_path("../../fixtures/conversation_tidy_bundle", __dir__) }
  let(:bundle) { load_bundle(dir) }
  let(:big) { "x" * 9000 }

  def step(n, output)
    [{ role: "model", content: "", tool_calls: [{ id: "c#{n}", name: "execute", arguments: { "command" => "make #{n}" } }] },
     { role: "tool_response", content: "[execute]\n#{output}", tool_call_id: "c#{n}", tool_ids: ["t#{n}"] }]
  end

  def conversation
    [{ role: "system", content: "base" }, { role: "user", content: "build it, my key is sk-abcdef123\n#{"the plan. " * 1200}" },
     *step(1, big), *step(2, "ok"), { role: "model", content: "Built." }, { role: "user", content: "thanks" },
     { role: "model", content: "You're welcome." }]
  end

  def sent(entries) = Samagotchi::Prompt.sent(Samagotchi::LLMContextView.new(strategy: []).messages(entries))

  before { require "samagotchi/prompt" }

  it "masks the key in the user's message from the next request once the user allows it, and asks once" do
    bundle.set(conversation: conversation)
    bundle.edit_answers << :allow

    bundle.fire(:before_generation)
    bundle.fire(:before_generation)

    expect(bundle.edit_asks.map(&:rule)).to eq(["llm-context-edit"])
    expect(sent(bundle.conversation)[1][:content]).to start_with("(edited by conversation-tidy: redact: API key)\nbuild it, my key is [redacted]\n")
    expect(bundle.conversation[1][:content]).to include("sk-abcdef123")
  end

  it "changes nothing after a Deny" do
    bundle.set(conversation: conversation)
    bundle.fire(:before_generation)

    expect(bundle.edit_asks.size).to eq(1)
    expect(sent(bundle.conversation)[1][:content]).to include("sk-abcdef123")
  end

  it "drops the big output between turns, says the cost, and takes it back with /tidy undo" do
    bundle.set(conversation: conversation, running: false)

    answer = bundle.command("/tidy")
    expect(answer).to match(/\Adropped t1 \((b[0-9a-f]{4})\)\. Frees about \S+ tokens\. The next turn reads/)
    batch = answer[/\((b[0-9a-f]{4})\)/, 1]
    expect(sent(bundle.conversation).map { |m| m[:content] }.join).not_to include(big)
    expect(bundle.edit_asks).to be_empty

    expect(bundle.command("/tidy undo #{batch}")).to start_with("restored #{batch}. The next turn reads")
    expect(sent(bundle.conversation).map { |m| m[:content] }.join).to include(big)
  end

  it "refuses to take back an edit it didn't make" do
    entries = conversation
    Samagotchi::LLMContextBatch.call(entries, Samagotchi::LLMContextBatch::Request.new(
      ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: ["t1"])], note: ""
    ), actor: "user")
    bundle.set(conversation: entries, running: false)

    expect(bundle.command("/tidy undo t1")).to eq("t1: made by the user: a plugin takes back its own edits only")
  end

  it "is refused in a participant's turn, as chi refuses it" do
    bundle.set(conversation: conversation, turn_author: "p:p_0123abcd")
    expect { bundle.fire(:before_generation) }.to raise_error(Samagotchi::Testing::HookFailed, /ConversationError: a participant's turn/)
  end
end
