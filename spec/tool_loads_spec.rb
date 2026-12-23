# frozen_string_literal: true

require "tmpdir"
require "samagotchi/session"
require "samagotchi/tool_loads"

RSpec.describe Samagotchi::ToolLoads do
  describe ".added" do
    let(:messages) do
      [{ role: "user", content: "hi" }, described_class.entry(%w[execute mcp_read], by: "loader"),
       { role: "model", content: "ok" }, described_class.entry(%w[forget], by: "other")]
    end

    it "names what the tool change entries added" do
      expect(described_class.added(messages)).to eq(%w[execute mcp_read forget])
      expect(described_class.added(nil)).to eq([])
    end

    # The entry's {add:, by:} comes back with string keys inside
    # (SessionMessages.symbolize converts the message's own keys).
    it "names them after a save and a load" do
      Dir.mktmpdir do |dir|
        session = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd)
        session.messages = messages
        session.save(state_dir: dir)
        loaded = Samagotchi::Session.load(session.id, state_dir: dir).messages

        expect(loaded[1][:tool_change].keys).to all(be_a(String))
        expect(described_class.added(loaded)).to eq(%w[execute mcp_read forget])
      end
    end
  end
end
