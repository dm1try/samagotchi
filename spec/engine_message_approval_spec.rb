# frozen_string_literal: true

require "tmpdir"
require "yaml"
require "samagotchi/engine"
require "samagotchi/session"
require "support/test_backend"
require "support/thinking_off"
require_relative "support/fake_chat_adapter"

# The Engine's half of an approval given in the message
# (docs/guardrails.md, "Asked for in your message"): the turn's typed prompt,
# the lines that came in after it, and the second question's client.
RSpec.describe Samagotchi::Engine, "an approval given in the message" do
  include_context "thinking off"

  let(:base) { File.realpath(Dir.mktmpdir("engine-message-approval")) }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: base) }
  let(:tab) { Samagotchi::TurnOrigin.new(client_id: "web:tab1") }
  let(:message_approval) { "on" }
  let(:judged) { [] }
  let(:cards) { [] }

  around do |example|
    config_dir = File.realpath(Dir.mktmpdir("engine-message-approval-config"))
    with_config_home(config_dir) do
      config = { "default" => { "model" => "m" }, "system_one" => { "host" => "default", "model" => "judge" },
                 "guardrails" => { "rules" => [{ "id" => "marks", "tool" => "shell", "command" => "touch", "verdict" => "ask", "reason" => "marks" }],
                                   "system_one" => { "mode" => "on", "rules" => "marks", "message_approval" => message_approval } } }
      File.write(File.join(config_dir, "samagotchi", "config.yml"), YAML.dump(config))
      with_env("XDG_STATE_HOME" => base) { example.run }
    end
  ensure
    FileUtils.rm_rf([base, config_dir])
  end

  before do
    allow_any_instance_of(Samagotchi::SystemOne::HttpBackend).to receive(:ask) do |_backend, state:, questions:, observer: nil, **|
      observer&.call(model: "judge")
      judged << [questions.first.id, state["messages"]]
      questions.to_h { |question| [question.id, Samagotchi::SystemOne::Answer.new(id: question.id, type: :noul, noul: 0.97)] }
    end
  end

  # A turn on +prompt+ that touches a file in each of +calls+ steps: what
  # the judge was asked is in #judged, the cards that opened in #cards.
  def run(prompt = "touch it", calls: 1, drains: [], **options)
    steps = Array.new(calls) { |index| FakeChatAdapter.tools(["c#{index}", "execute", { "command" => "touch #{base}/f#{index}" }]) }
    engine = chat_engine(FakeChatAdapter.new(*steps, FakeChatAdapter.text("done")), model_name: "m")
    engine.guardrail_state_dir = File.join(base, "samagotchi", "sessions")
    engine.interface = :worker
    allow(engine).to receive(:open_question) do |fields|
      cards << fields
      Samagotchi::QuestionAnswer.new(id: fields[:id], selected: ["Allow once"], selected_indices: [0])
    end
    engine.run_turn(session, prompt, origin: tab, pending_input: -> { drains.shift.to_a }, **options)
    engine
  end

  def second_asks = judged.select { |id, _| id == "asked" }

  it "runs the call the typed prompt asked for with no card, and saves the second ask as approvals.message" do
    engine = run
    expect(second_asks).to eq([["asked", ["touch it"]]])
    expect(cards).to be_empty
    expect(File).to exist(File.join(base, "f0"))
    runs = Samagotchi::SystemOne::RunsStore.new(File.dirname(engine.session_state_dir)).lines("approvals.message")
    expect(runs.select { |line| line["kind"] == "run" }.size).to eq(1)
  end

  it "counts only the lines of this turn: an earlier turn's merged line changes nothing" do
    session.messages = [{ role: "user", content: "before", turn_id: "t0" }, { role: "user", kind: "input", content: "wait, don't" },
                        { role: "model", content: "ok" }]
    run
    expect(second_asks.size).to eq(1)
    expect(cards).to be_empty
  end

  it "shows the card for a call after a line merged into the turn, whoever's it is" do
    run(calls: 2, drains: [[], ["wait, don't touch the second yet"]])
    expect(second_asks.size).to eq(1)
    expect(cards.size).to eq(1)

    judged.clear
    run(drains: [[Samagotchi::Steer::Line.new(text: "a report", source: "delegate_report")]])
    expect(second_asks).to be_empty
  end

  it "shows the card while a person's line waits to be merged" do
    asked_with = []
    run(input_waiting: ->(**options) { (asked_with << options) && true })
    expect(second_asks).to be_empty
    expect(cards.size).to eq(1)
    expect(asked_with).to include({ person: true })
  end

  it "shows the card when the inbox can't be read" do
    run(input_waiting: ->(**) { raise Errno::EACCES })
    expect(second_asks).to be_empty
    expect(cards.size).to eq(1)
  end

  it "takes no continue's, Verify's or Revise's text as typed" do
    session.messages = [{ role: "user", content: "touch it", turn_id: "t0" }]
    session.last_prompt = "touch it"
    run(nil, continue: true)
    run(verify: { "turn_id" => "t0", "text" => "a claim" })
    run(revises: { "turn_id" => "t0" })
    expect(second_asks).to be_empty
    expect(cards.size).to eq(3)
  end

  context "with message_approval off" do
    let(:message_approval) { "off" }

    it "asks the first question only" do
      run
      expect(judged.map(&:first)).to eq(["allow"])
      expect(cards.size).to eq(1)
    end
  end
end
