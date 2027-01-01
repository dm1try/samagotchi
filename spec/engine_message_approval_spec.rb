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
  let(:tab) { Samagotchi::TurnOrigin.new(client_id: "web:ab12cd34") }
  let(:message_approval) { "on" }
  let(:judged) { [] }
  let(:cards) { [] }

  around do |example|
    config_dir = File.realpath(Dir.mktmpdir("engine-message-approval-config"))
    with_config_home(config_dir) do
      config = { "default" => { "model" => "m" }, "system_one" => { "host" => "default", "model" => "judge" },
                 "guardrails" => { "rules" => [{ "id" => "marks", "tool" => "shell", "command" => "touch", "verdict" => "ask", "reason" => "marks" },
                                               { "id" => "folders", "tool" => "shell", "command" => "mkdir", "verdict" => "ask", "reason" => "folders" }],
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
      score = state["command"].to_s.include?("unsure") ? 0.5 : 0.97
      questions.to_h { |question| [question.id, Samagotchi::SystemOne::Answer.new(id: question.id, type: :noul, noul: score)] }
    end
  end

  # A turn on +prompt+ that touches a file in each of +calls+ steps, after
  # the +first+ steps: what the judge was asked is in #judged, the questions
  # that opened in #cards. Each is answered with the next of +answers+ (an
  # option's text, or :dismiss), then with its first option.
  def run(prompt = "touch it", calls: 1, first: [], answers: [], drains: [], origin: tab, **options)
    steps = first + Array.new(calls) { |index| step("touch #{base}/f#{index}") }
    engine = chat_engine(FakeChatAdapter.new(*steps, FakeChatAdapter.text("done")), model_name: "m")
    engine.guardrail_state_dir = File.join(base, "samagotchi", "sessions")
    engine.interface = :worker
    engine.set_question_sync_handler do |question|
      cards << question
      picked = answers.shift || question[:options].first
      next if picked == :dismiss

      { selected: [picked], selected_indices: [question[:options].index(picked)] }
    end
    engine.run_turn(session, prompt, origin: origin, pending_input: -> { drains.shift.to_a }, **options)
    engine
  end

  def step(command) = FakeChatAdapter.tools(["c-#{command.hash}", "execute", { "command" => command }])

  def question_step
    FakeChatAdapter.tools(["q", "ask_user_question", { "question" => "Which one?", "options" => %w[one two] }])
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

  it "never shows the judge a message another session forwarded here, in its turn or in a later typed one" do
    forward = "forward:abcd1234"
    run("touch every file", origin: Samagotchi::TurnOrigin.new(client_id: forward), opener_source: forward)
    expect(second_asks).to be_empty
    expect(cards.size).to eq(1)
    expect(session.messages.find { |message| message[:source] == forward }).to include(content: "touch every file")

    run("look around")
    expect(second_asks).to eq([["asked", ["look around"]]])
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

  # The owner's answer is newer than their message, like a merged line.
  describe "after an answer of the owner's in the same turn" do
    # A card of a rule that isn't listed, and one the judge scores low.
    { "a rule that isn't listed" => %w[mkdir other], "a call that scored low" => %w[touch unsure] }.each do |what, (command, name)|
      ["Deny", :dismiss].each do |answer|
        it "shows the next card after #{answer == :dismiss ? "a dismissed" : "a denied"} card of #{what}" do
          run(first: [step("#{command} #{base}/#{name}")], answers: [answer])
          expect(cards.size).to eq(2)
          expect(second_asks).to be_empty
        end
      end

      it "goes on after an Allow on the card of #{what}" do
        run(first: [step("#{command} #{base}/#{name}")])
        expect(cards.size).to eq(1)
        expect(second_asks.size).to eq(1)
      end
    end

    it "shows the card after a question of the model's, answered or dismissed" do
      ["two", :dismiss].each do |answer|
        cards.clear
        run(first: [question_step], answers: [answer])
        expect(cards.map { |card| card[:question] }).to match(["Which one?", /touch/])
      end
      expect(second_asks).to be_empty
    end

    it "shows every later card of that turn, also after an Allow" do
      run(calls: 2, first: [step("mkdir #{base}/other")], answers: ["Deny"])
      expect(cards.size).to eq(3)
      expect(second_asks).to be_empty
    end

    it "is on again in the next turn of the same engine" do
      engine = run(first: [step("mkdir #{base}/other")], answers: ["Deny"])
      cards.clear
      engine.instance_variable_get(:@host_registry).adapter_for("default").enqueue(step("touch #{base}/next"), FakeChatAdapter.text("done"))
      engine.run_turn(session, "touch the next", origin: tab)
      expect(cards).to be_empty
      expect(second_asks.map(&:last)).to eq([["touch the next"]])
    end

    it "takes a relayed card like its own, and a hook's question as no answer to the message" do
      engine = run
      state = engine.instance_variable_get(:@turn_state)
      closed = lambda do |fields, answer|
        id = SecureRandom.uuid
        state.begin!(controller: nil, sink: nil, context: Samagotchi::TurnContext.none(id: id))
        engine.send(:question_closed, fields, answer, id)
        state.owner_answered?(id).tap { state.finish! }
      end
      card = { kind: "approval", approval: { scopes: %w[once] }, relay: { id: "r" } }
      picked = ->(index) { Samagotchi::QuestionAnswer.new(id: "q", selected: ["x"], selected_indices: [index]) }
      expect(closed.call(card, picked.call(0))).to be(false)
      expect(closed.call(card, picked.call(1))).to be(true)
      expect(closed.call(card, { error: "cancelled", reason: "unanswered" })).to be(true)
      expect(closed.call(card, nil)).to be(true)
      expect(closed.call({ kind: "hook" }, picked.call(1))).to be(false)
    end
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
