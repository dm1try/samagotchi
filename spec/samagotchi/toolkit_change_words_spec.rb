# frozen_string_literal: true

require "spec_helper"
require "samagotchi/toolkit"

RSpec.describe Samagotchi::Toolkit::ChangeWords do
  def resolved(name:, all_core: false, core: [], added: [], removed: [], groups: :all)
    Samagotchi::Toolkit::Resolved.new(name: name, all_core: all_core, core: core, added: added,
                                      removed: removed, groups: groups)
  end

  it "names a removed-tools change" do
    before = resolved(name: "coding", added: %w[delegate])
    after = resolved(name: "coding", added: [], removed: %w[delegate])

    words = described_class.resolved(before, after)
    expect(words).to include("removes delegate (call_tool can't reach it)")
    expect(words).not_to include("leaves out delegate")
  end

  it "names a hard removed tool once when it is also dropped from added" do
    before = resolved(name: "coding", added: %w[delegate web_fetch])
    after = resolved(name: "coding", added: [], removed: %w[delegate])

    words = described_class.resolved(before, after)
    expect(words).to include("removes delegate (call_tool can't reach it)")
    expect(words).to include("leaves out web_fetch")
    expect(words.scan("delegate").size).to eq(1)
  end

  it "uses the module's group change wording" do
    before = resolved(name: "coding", groups: :all)
    after = resolved(name: "coding", groups: ["chrome"])

    words = described_class.resolved(before, after)
    expect(words).to include("limits groups to chrome")
    expect(words).not_to include("changes groups")
  end
end
