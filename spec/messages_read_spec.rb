# frozen_string_literal: true

require "spec_helper"
require "samagotchi/messages_read"
require "samagotchi/plugin/conversation"

RSpec.describe Samagotchi::MessagesRead do
  let(:session) { Struct.new(:messages).new([{ role: "user", content: "hi" }]) }

  it "is current while the session holds the same list at the same size" do
    read = described_class.of(session)

    expect(read.current?(session)).to be(true)
  end

  it "is stale for a new list, a list grown in place, another session or none" do
    read = described_class.of(session)
    other = Struct.new(:messages).new(session.messages)

    expect(read.current?(other)).to be(false)
    expect(read.current?(nil)).to be(false)
    session.messages << { role: "user", content: "more" }
    expect(read.current?(session)).to be(false)
    session.messages = session.messages.dup
    expect(described_class.of(session).current?(session)).to be(true)
    expect(read.current?(session)).to be(false)
    expect(described_class.of(nil).current?(nil)).to be(false)
  end

  it "says the plugin road's words for the same case" do
    expect(Samagotchi::MessagesChanged.new.message).to eq(Samagotchi::Plugin::Conversation::WORDS.fetch(:changed))
  end
end
