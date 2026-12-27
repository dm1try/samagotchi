# frozen_string_literal: true

require "samagotchi/testing/rspec"

RSpec.describe "The check-in bundle in real turns", :bundle do
  let(:settings) { { "after" => 2, "every" => 10 } }
  let(:session) { start_session(File.expand_path("..", __dir__), settings: settings) }
  let(:call) { { tool: "execute", args: { command: "true" } } }

  it "a Nudge pressed mid-turn joins the turn, and the card closes" do
    nudge = lambda do
      expect(session.cards.last).to include(title: "2 tool calls, no answer yet", in_turn: true)
      expect(session.command("/checkin nudge")).to be_nil
      call
    end
    expect(session.turn("look around", answers: [call, call, nudge, "found it"])).to eq("found it")
    expect(session.steers.map(&:text)).to match([a_string_starting_with("You've made 2 tool calls")])
    expect(session.requests.last.messages.map { |m| m[:content] }).to include(a_string_including("You've made 2 tool calls"))
    expect(session.cards.last).to include(id: session.cards.first[:id], body: "Nudged the model at 2 tool calls.")
  end

  it "a Nudge that comes with the final answer says it wasn't sent" do
    nudge = lambda do
      session.command("/checkin nudge")
      "found it"
    end
    session.turn("look around", answers: [call, call, nudge])
    expect(session.steers).to be_empty
    expect(session.cards.map { |c| c[:body] }).to include("Nudged the model at 2 tool calls.")
    expect(session.cards.last[:body]).to eq("The answer came first; nudge not sent.")
  end

  it "Stop ends the turn" do
    stop = lambda do
      session.command("/checkin stop")
      call
    end
    expect(session.turn("look around", answers: [call, call, stop, "never"])).to be_nil
    expect(session.cards.last[:body]).to start_with("Stopped the turn")
  end

  it "between turns" do
    expect(session.command("/checkin nudge")).to eq("check-in: no turn running")
    expect(session.command("/checkin 7")).to include("after 7")
  end

  it "released kit: no judgment asked" do
    session.turn("look around", answers: [call, call, "found it"])
    expect(session.cards.last[:title]).to eq("check-in")
    expect(session.model_requests).to be_empty
  end

  context "in nudge mode" do
    let(:settings) { { "after" => 2, "mode" => "nudge", "message" => "{calls} calls so far: answer now." } }

    it "nudges by itself" do
      session.turn("go", answers: [call, call, "answered"])
      expect(session.steers.map(&:text)).to eq(["2 calls so far: answer now."])
      expect(session.notices.map(&:text)).to include("nudged the model after 2 tool calls")
    end
  end
end
