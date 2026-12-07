# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"
require "samagotchi/participant_turns"
require "samagotchi/participant_projector"
require "samagotchi/bridge/turn_ranges"
require "samagotchi/web/app"
require_relative "support/participant_stream_session"
require_relative "support/participant_chain"

# The worker-side display (ParticipantTurns, the participant audience's
# turn reads) against chi web's: a turn's items read from that turn's own
# messages are the items chi web's whole-conversation read gives that
# turn (the display-parity spec of the audience plan, P1.2 step 1).
RSpec.describe Samagotchi::ParticipantTurns do
  let(:viewer) { ParticipantStreamSession.viewer }
  let(:cwd) { ParticipantStreamSession::CWD }
  let(:app) { Samagotchi::Web::App.new(state_dir: Dir.mktmpdir("participant-turns")) }

  def symbolized(messages) = messages.map { |message| message.transform_keys(&:to_sym) }

  # chi web's display (MessageDisplay#messages_for_display, as the owner's
  # show reads it) of the visible messages (ParticipantTurns.visible), the
  # whole conversation at once: what each turn read alone must give.
  def web_display(messages)
    app.send(:messages_for_display, Samagotchi::ParticipantTurns.visible(messages), parts: true, cwd: cwd, markdown: false)
  end

  def items(shown, automatic: [])
    ParticipantChain.new(viewer).turn_items(shown, automatic: automatic)
  end

  # Each range's items from its own messages (read from its opening when
  # that sits before it: a wake turn's note), in order.
  def per_turn(messages, automatic: [])
    Samagotchi::Bridge::TurnRanges.of(messages).to_h do |range|
      from = [range.opening || range.from, range.from].min
      [range.id, items(described_class.display(messages[from...range.to], cwd: cwd), automatic: automatic)]
    end
  end

  def scenarios
    Dir[File.join(ParticipantStreamSession::SCENARIO_DIR, "*.json")].to_h do |file|
      [File.basename(file, ".json"), symbolized(JSON.parse(File.read(file))["messages"])]
    end.merge("recorded" => symbolized(ParticipantStreamSession.build[:messages]))
  end

  it "builds what chi web builds for every turn of every scenario and the recorded session" do
    scenarios.each do |name, messages|
      whole = items(web_display(messages))
      expect(per_turn(messages).values.flatten(1)).to eq(whole), name
    end
  end

  it "gives each turn of the recorded session the items chi web's read groups under its prompt" do
    messages = symbolized(ParticipantStreamSession.build[:messages])
    whole = items(web_display(messages))
    by_turn = whole.slice_before { |item| item[:role] == "user" && item[:turn_id] && !item[:merged] }
                   .to_h { |turn| [turn.first[:turn_id], turn] }
    per_turn(messages).each { |turn_id, got| expect(got).to eq(by_turn.fetch(turn_id)), turn_id }
  end

  it "marks the same turns automatic from a turn's own messages as from the whole conversation" do
    messages = symbolized(ParticipantStreamSession.build[:messages])
    ids = described_class.automatic_ids([{ "id" => "turn-key-texts", "automatic" => true }], live: ["turn-restart"],
                                                                                            first_turn_id: described_class.first_turn_id(messages))
    expect(ids).to include("turn-key-texts", "turn-restart", described_class.first_turn_id(messages))
    whole = items(web_display(messages), automatic: ids)
    expect(per_turn(messages, automatic: ids).values.flatten(1)).to eq(whole)
    automatic = whole.select { |item| item[:automatic] }.map { |item| item[:turn_id] }
    expect(automatic).to include("turn-key-texts", "turn-restart")
  end

  it "tells an automatic turn from its own saved prompt: a client that is no person's" do
    messages = [{ role: "user", content: "remind", turn_id: "t-auto", client_id: "automatic:reminder" },
                { role: "user", content: "mine", turn_id: "t-web", client_id: "web:tab" },
                { role: "user", content: "in-process", turn_id: "t-none" }]
    expect(described_class.automatic_ids([], messages: messages).to_a).to eq(["t-auto"])
  end

  it "reads the records of a session's analytics file, none without one" do
    Dir.mktmpdir do |dir|
      expect(described_class.records(dir)).to eq([])
      File.write(File.join(dir, "analytics.json"), JSON.generate(turn_records: [{ id: "t1", automatic: true }]))
      expect(described_class.records(dir)).to eq([{ "id" => "t1", "automatic" => true }])
    end
  end
end
