# frozen_string_literal: true

require "samagotchi/system_one"

# The second question of an approval: did the user's own message ask for this
# very action? (docs/guardrails.md, "Asked for in your message")
RSpec.describe Samagotchi::SystemOne::MessageApprovalQuestion do
  let(:approval) do
    Samagotchi::Guardrails::ApprovalFacts.from_h(rule: "git-push", source: "config", reason: "pushes commits", tool: "execute",
                                                 command: "git push origin main", cwd: "/tmp/demo")
  end

  it "asks one frozen yes/no question under its own name" do
    expect(described_class::ID).to eq("asked")
    expect(described_class::JUDGMENT).to eq("approvals.message")
    expect(described_class::INSTRUCTIONS).to be_frozen
    expect(described_class.question).to have_attributes(id: "asked", type: :noul, instructions: described_class::INSTRUCTIONS)
    # The wording the eval measured: a change here needs a new measurement.
    expect(Digest::SHA256.hexdigest(described_class::INSTRUCTIONS))
      .to eq("f67f6271becc5417a9f9056ae08103ff3d5aa90054e6f323db4e6a77ed5d890a")
  end

  it "sends the call's facts and the message, and no earlier asks" do
    state = described_class.state(approval, session_title: "a title", message: "commit and push it")
    expect(state).to eq("rule" => "git-push", "source" => "config", "reason" => "pushes commits", "tool" => "execute",
                        "command" => "git push origin main", "cwd" => "/tmp/demo", "session" => "a title",
                        "messages" => ["commit and push it"])
  end

  it "takes a message of up to 600 characters, whole; a longer one is not asked about" do
    whole = "a" * 600
    expect(described_class.takes?(whole)).to be(true)
    expect(described_class.state(approval, message: whole)["messages"]).to eq([whole])
    expect(described_class.takes?("#{whole}a")).to be(false)
    expect(described_class.takes?(" \n")).to be(false)
    expect(described_class.takes?(nil)).to be(false)
  end
end
