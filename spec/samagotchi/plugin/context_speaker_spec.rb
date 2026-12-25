# frozen_string_literal: true

require "spec_helper"
require "samagotchi/testing/rspec"
require "support/speaker_fixtures"

# ctx.speaker(message): who wrote a message of ctx.messages or
# ctx.sessions.read (Speaker.of), through a test kit's real Plugin::Context.
RSpec.describe "ctx.speaker", :bundle do
  let(:ctx) { shipped_bundle("loop-guard").ctx }

  {
    "owner prompt" => :owner, "participant prompt" => :participant, "participant input" => :participant,
    "shell line" => :chi, "system note" => :chi, "input, chi send" => :sender, "steer, agent" => :sender,
    "steer, plugin" => :plugin, "input, plugin_send" => :plugin, "model answer" => :model,
    "tool response" => :tool, "not a hash" => nil
  }.each do |label, speaker|
    it "reads #{label} as #{speaker.inspect}" do
      expect(ctx.speaker(SpeakerFixtures::MESSAGES.fetch(label))).to eq(speaker)
    end
  end

  it "reads a frozen ctx.messages entry" do
    expect(ctx.speaker({ "role" => "user", "kind" => "input", "content" => "x" }.freeze)).to eq(:owner)
  end
end
