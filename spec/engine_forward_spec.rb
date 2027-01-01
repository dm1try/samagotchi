# frozen_string_literal: true

require "tmpdir"
require "samagotchi/engine"
require "samagotchi/session_manager"
require "support/test_backend"
require "support/thinking_off"
require_relative "support/fake_chat_adapter"

# forward called in real turns of an Engine: the words come from the turn
# and the saved conversation, and the count is the turn's.
RSpec.describe Samagotchi::Engine, "a turn that forwards" do
  include_context "thinking off"

  let(:base) { File.realpath(Dir.mktmpdir("engine-forward")) }
  let(:state_dir) { File.join(base, "samagotchi", "sessions") }
  let(:session) { saved }
  let(:target) { saved }
  let(:sent) { [] }

  around do |example|
    with_env("XDG_STATE_HOME" => base) { example.run }
  ensure
    FileUtils.rm_rf(base)
  end

  before do
    allow(Samagotchi::SessionManager).to receive(:deliver_turn) do |_id, prompt:, client_id:, **|
      sent << [client_id, prompt]
      Samagotchi::SessionManager::DeliverResult.new(status: :accepted, ack: { "delivery" => "next_step" })
    end
  end

  def saved
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: base).tap { |s| s.save(state_dir: state_dir) }
  end

  # One Engine's turns, each {prompt => the forward calls its model makes};
  # the tool results of each.
  def turns(*given)
    steps = given.flat_map do |turn|
      turn[:calls].map { |args| FakeChatAdapter.tools(["c#{args.hash}", "forward", { "session" => target.id, **args }]) } +
        [FakeChatAdapter.text("done")]
    end
    engine = chat_engine(FakeChatAdapter.new(*steps), model_name: "m")
    engine.guardrail_state_dir = state_dir
    given.map do |turn|
      before = session.messages.size
      engine.run_turn(session, turn[:prompt], origin: Samagotchi::TurnOrigin.new(client_id: turn[:from] || "web:ab12cd34"))
      session.messages.drop(before).select { |message| message[:role].to_s == "tool_response" }.map { |message| message[:content].to_s }
    end
  end

  it "sends what the user typed, not what the model wrote, and the earlier message for previous and both" do
    turns({ prompt: "add 1 bag of Brazil", calls: [] },
          { prompt: "coffee", calls: [{ "message" => "previous", "note" => "a coffee list" }, { "message" => "both", "text" => "buy rwanda" }] })

    expect(sent.map(&:first).uniq).to eq(["forward:#{session.id[0, 8]}"])
    expect(sent[0].last).to eq("add 1 bag of Brazil\n\nNote from that session's model: a coffee list")
    expect(sent[1].last).to match(/\ASent \d\d:\d\d:\nadd 1 bag of Brazil\n\nSent \d\d:\d\d:\ncoffee\z/)
  end

  it "sends three in a turn, the next turn three more; an agent's turn none" do
    first, second, agents = turns({ prompt: "one", calls: Array.new(4) { |n| { "note" => "n#{n}" } } },
                                  { prompt: "two", calls: [{}] }, { prompt: "from codex", calls: [{}], from: "agent:codex" })
    expect(first.join.scan("Forwarded").size).to eq(3)
    expect(first.join).to include("Error: 3 messages were forwarded in this turn already")
    expect(second.join).to include("Forwarded")
    expect(agents.join).to include("this turn has none")
    expect(sent.map { |_, text| text.lines.first.strip }).to eq(%w[one one one two])
  end
end
