# frozen_string_literal: true

require "open3"
require "rbconfig"
require "samagotchi/speaker"
require "support/speaker_fixtures"

RSpec.describe Samagotchi::Speaker do
  # Speaker.of per fixture: one row of its table each (the table's order).
  SPEAKER_OF = {
    "not a hash" => nil,
    # A participant's by author, any kind; by a participant source.
    "participant prompt" => :participant,
    "participant prompt, no name (string keys)" => :participant,
    "participant input" => :participant,
    "participant steer" => :participant,
    "participant source, no author" => :participant,
    "participant client source" => :participant,
    # chi's lines in the user's place.
    "recovery" => :chi,
    "shell line" => :chi,
    "continue reason line" => :chi,
    # A steer: no source, "" or "user" the owner's; a named sender's; any other a plugin's.
    "steer, no source" => :owner,
    "steer, empty source" => :owner,
    "steer, user source (string keys)" => :owner,
    "steer, parent agent" => :sender,
    "steer, chi send" => :sender,
    "steer, agent" => :sender,
    "steer, session" => :sender,
    "steer, automatic" => :sender,
    "steer, plugin" => :plugin,
    "steer, plugin_send" => :plugin,
    # An input: no source the owner's; plugin_send a plugin's; any other source a sender's.
    "input, no source" => :owner,
    "input, empty source" => :owner,
    "input, turn start" => :owner,
    "mid-turn input typed as !(" => :owner,
    "input, plugin_send" => :plugin,
    "input, delegate report" => :sender,
    "input, chi send" => :sender,
    "input, agent (string keys)" => :sender,
    "input, automatic" => :sender,
    "input, unknown source" => :sender,
    # No kind: the same, by source.
    "owner prompt" => :owner,
    "owner prompt (string keys)" => :owner,
    "owner prompt, author owner" => :owner,
    "owner prompt, reply line" => :owner,
    "shell-looking prompt with a turn id" => :owner,
    "opener, plugin_send" => :plugin,
    "opener, agent" => :sender,
    "opener, session (string keys)" => :sender,
    # Any other kind of user line: chi's.
    "user note" => :chi,
    "user reminder" => :chi,
    "objectives note" => :chi,
    # Other roles.
    "system note" => :chi,
    "system turn start" => :chi,
    "model answer" => :model,
    "assistant answer (string keys)" => :model,
    "tool response" => :tool,
    "tool (string keys)" => :tool,
    "unknown role" => :chi,
    "no role" => :chi
  }.freeze

  SPEAKER_OF.each do |label, speaker|
    it "reads #{label} as #{speaker.inspect}" do
      expect(described_class.of(SpeakerFixtures::MESSAGES.fetch(label))).to eq(speaker)
    end
  end

  it "has a row for every fixture" do
    expect(SPEAKER_OF.keys).to match_array(SpeakerFixtures::MESSAGES.keys)
  end

  it "takes an author over a sender's source" do
    expect(described_class.of({ role: "user", kind: "input", source: "chi_send", author: "p:x" })).to eq(:participant)
    expect(described_class.of({ "role" => "user", "kind" => "steer", "source" => "check-in", "author" => "owner" }))
      .to eq(:plugin)
  end

  it "loads alone, without Steer" do
    lib = File.expand_path("../lib", __dir__)
    script = 'require "samagotchi/speaker"; abort "steer" if defined?(Samagotchi::Steer)'
    _out, err, status = Open3.capture3(RbConfig.ruby, "-w", "-I", lib, "-e", script)
    expect(status).to be_success, err
  end
end
