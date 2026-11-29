# frozen_string_literal: true

require "samagotchi/system_one/approval_choice"

RSpec.describe "Samagotchi::SystemOne::ApprovalLabel.choice" do
  let(:scopes) { %w[once repo] }

  def choice(index) = Samagotchi::SystemOne::ApprovalLabel.choice(index, scopes)

  it "is a denial for no selected index" do
    expect(choice(nil)).to eq("deny")
  end

  it "is allow_once for the once scope" do
    expect(choice(0)).to eq("allow_once")
  end

  it "is allow_wide for any wider scope" do
    expect(choice(1)).to eq("allow_wide")
  end

  it "is a denial for an index past the offered scopes" do
    expect(choice(2)).to eq("deny")
  end

  it "is a denial when no scopes were offered" do
    expect(Samagotchi::SystemOne::ApprovalLabel.choice(0, [])).to eq("deny")
  end
end
