# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "rack/mock"

require "samagotchi/web/app"
require "samagotchi/grants"
require "samagotchi/participants"
require "samagotchi/participant_projector"
require_relative "support/participant_stream_session"
require_relative "support/participant_fold"

# The audience streams plan's P0 spikes (a participant audience fed by the
# worker, its snapshot a fold of its own events), over the recorded session
# (ParticipantStreamSession):
# (b) a fold built only from the projector's events gives today's
#     participant show (its messages, each finished turn's drawing), but
#     for the differences named in #known_diffs;
# (c) the snapshot/feed lag: an audience attached at any point (finished
#     turns backfilled by #turn_items, a turn it joins blind completed by
#     #turn_items at its end) and read at any later point (the fold's
#     snapshot, then the rest of its events) shows every turn exactly once.
# Spike (a) is spec/web/participant_stream_golden_spec.rb; (d) is
# script/participant-projector-cost.
RSpec.describe "the participant projector's spikes" do
  let(:owner_token) { "t0ken-t0ken-t0ken-t0ken-t0ken-t0ken-t0ken" }
  let(:lan_ip) { "192.168.1.55" }
  let(:root) { File.realpath(Dir.mktmpdir("participant-spikes")) }
  let(:state_dir) { File.join(root, "samagotchi", "sessions") }
  let(:grants) { Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: state_dir)) }
  let(:app) do
    Samagotchi::Web::App.new(state_dir: state_dir, bridge_wait_timeout: 0, grants: grants, lan: { ip: lan_ip, token: owner_token })
  end
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: ParticipantStreamSession::CWD).tap do |s|
      s.save(state_dir: state_dir)
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(s.id, state_dir: state_dir))
    end
  end
  let(:issued) { Samagotchi::Participants.invite(grants, session_id: session.id, name: "Ana", state_dir: state_dir) }
  let(:recorded) { ParticipantStreamSession.build(author: issued.grant.author) }
  let(:events) { recorded[:events] }
  # The show's viewer (ParticipantReview#participant_viewer).
  let(:viewer) { Samagotchi::Redact::Viewer.new(author: issued.grant.author, cwd: session.working_directory, secrets: app.send(:owner_secrets)) }

  before do
    session.messages = recorded[:messages].map { |message| message.transform_keys(&:to_sym) }
    session.save(state_dir: state_dir)
  end

  after { FileUtils.remove_entry(root) }

  def show
    env = Rack::MockRequest.env_for("/api/sessions/#{session.id}")
    env["HTTP_HOST"] = "#{lan_ip}:4567"
    env["REMOTE_ADDR"] = "192.168.1.20"
    env["HTTP_AUTHORIZATION"] = "Bearer #{issued.token}"
    status, _headers, chunks = app.call(env)
    expect(status).to eq(200)
    JSON.parse(chunks.join, symbolize_names: true)
  end

  # The show's conversation display messages split by turn (a prompt with
  # its turn id opens one), as the worker would clone them at a boundary.
  def turn_messages
    raw = app.send(:visible_replies, session.messages)
    shown = app.send(:messages_for_display, raw, parts: true, cwd: session.working_directory, markdown: false)
    shown.slice_before { |message| message[:role] == "user" && message[:turn_id] && !message[:merged] }
         .select { |turn| turn.first[:turn_id] }.to_h { |turn| [turn.first[:turn_id].to_s, turn] }
  end

  # A show item in the fold's terms: no html (rendered by chi web), no
  # drawn stamp, no time on a reply (the stream's chunks carry none).
  def comparable(item)
    out = item.except(:html, :drawn)
    out[:role] == "assistant" ? out.except(:at) : out
  end

  # Items compared as a page draws them: a reply's text without the space
  # at its ends (the display strips it; the stream sends the line's "\n").
  # +drawing+: a prompt without what a drawing's start lacks today (its
  # wall time and participant_mode; the stream's turn_started has both).
  def normal(items, drawing: false)
    Array(items).map do |item|
      next item.merge(content: item[:content].strip) if item[:role] == "assistant"

      drawing ? item.except(:at, :participant_mode) : item
    end
  end

  # Feeds +events+ through a projector into a fold.
  def drive(projector, fold, events, turns) = drive_outputs(fold, projector, events.flat_map { |event| projector.event(event) }, turns)

  # Applies the projector's +outputs+ to +fold+; a withheld turn gets its
  # items from #turn_items over that turn's messages (in P1: cloned at the
  # boundary).
  def drive_outputs(fold, projector, outputs, turns)
    outputs.each do |out|
      fold.apply(out)
      fold.complete(fold.reread, projector.turn_items(turns.fetch(fold.reread))) if fold.reread
    end
    fold
  end

  # What a stream's events can't give that the show does, by turn: the
  # differences spike (b) names, each as what it makes of the show's
  # (normal) items; anything else in those turns still fails. Methods, not
  # constants: a constant in a describe block is top-level, beside every
  # other spec's.
  def known_diffs
    {
      # A person's line merged into the turn: input_merged carries no text (and
      # the owner's or another person's no origin): the show's merged user item
      # has no event to come from.
      "turn-merged" => ->(items) { items.reject { |item| item[:role] == "user" && item[:merged] } },
      # The hard cut (no safe cut in MAX_HELD * 4): the stream sends the line's
      # last unbroken run (with the rest of its line) as [redacted] (fail
      # closed); the show's message is whole and Redact finds no secret in it.
      "turn-long" => lambda { |items|
        run = /^\S{#{Samagotchi::ParticipantProjector::MAX_HELD * 4},}.*$/
        items.map { |item| item[:role] == "assistant" ? item.merge(content: item[:content].gsub(run, Samagotchi::Redact::MARK)) : item }
      }
    }
  end

  # The same for the drawings (a live line's events, KeyGuard per event, no
  # line holding): the hard cut only. A merged line is in neither.
  def known_drawing_diffs = known_diffs.slice("turn-long")

  # The turns whose fold (+got+) isn't the show's (+want+) as its known
  # difference makes it; each known difference must change its turn.
  def unexplained(want, got, known, drawing: false)
    want.keys.reject do |turn_id|
      shown = normal(want[turn_id], drawing: drawing)
      expected = known.fetch(turn_id, :itself.to_proc).call(shown)
      expect(expected).not_to eq(shown), "#{turn_id}: its known difference changes nothing" if known.key?(turn_id)
      normal(got[turn_id], drawing: drawing) == expected
    end
  end

  describe "(b) a fold of the projector's events against today's show" do
    it "gives the show's conversation for every turn but the known differences" do
      body = show
      fold = drive(Samagotchi::ParticipantProjector.new(viewer), ParticipantFold.new, events, turn_messages)
      shown = body[:messages].map { |item| comparable(item) }
      by_turn = ->(items) { items.slice_before { |item| item[:role] == "user" && item[:turn_id] && !item[:merged] }.to_h { |t| [t.first[:turn_id], t] } }
      want = by_turn.call(shown)
      got = by_turn.call(fold.items)
      expect(got.keys).to eq(want.keys)
      expect(want.keys).to include(*known_diffs.keys)
      diffs = unexplained(want, got, known_diffs)
      expect(diffs).to be_empty, lambda {
        diffs.map { |id| "#{id}:\n  show #{want[id].inspect}\n  fold #{got[id].inspect}" }.join("\n")
      }
      expect(fold.state).to eq(status: "idle", waiting: nil)
    end

    # The show's viewer.waiting_for_owner (ParticipantShow#participant_waiting:
    # the running turn's pending question's kind) from the fold's state.
    it "folds the state the show reads: running, and what it waits for the owner on" do
      asked = events.index { |event| event["type"] == "question_requested" }
      fold = drive(Samagotchi::ParticipantProjector.new(viewer), ParticipantFold.new, events.first(asked + 1), turn_messages)
      kind = Samagotchi::Web::ParticipantView.waiting_kind(events[asked]["pending_question"])
      expect(fold.state).to eq(status: "running", waiting: kind)
      fold = drive(Samagotchi::ParticipantProjector.new(viewer), fold, events.first(asked + 2).drop(asked + 1), turn_messages)
      expect(fold.state).to eq(status: "running", waiting: nil)
    end

    # The drawings a live session's lines hold (TurnAccumulator's fold of
    # the turn, Bridge::TurnDrawings#append), through the participant show's
    # read of them (ParticipantShow#participant_drawings_field): the
    # recorded session has no lines on disk (the show above makes its
    # drawings from the messages).
    def live_drawings(messages)
      lines = []
      line = Struct.new(:turn_id, :drawing, :end)
      accumulator = Samagotchi::Bridge::TurnAccumulator.new(
        on_turn_end: ->(turn, ended) { lines << line.new(turn[:turn_id], JSON.parse(JSON.generate(turn)), JSON.parse(JSON.generate(ended))) }
      )
      events.each do |event|
        event = JSON.parse(JSON.generate(event), symbolize_names: true)
        accumulator.call(event.merge(type: event[:type].to_sym))
      end
      stamped = messages.map { |item| item[:role] == "user" && item[:turn_id] ? item.merge(drawn: item[:turn_id]) : item }
      stamped = JSON.parse(JSON.generate(stamped))
      JSON.parse(JSON.generate(app.send(:participant_drawings_field, lines, stamped, viewer)[:turn_drawings]), symbolize_names: true)
    end

    it "gives each finished turn's live drawing as the show's, folded the same, but the known differences" do
      drawings = live_drawings(show[:messages])
      projector = Samagotchi::ParticipantProjector.new(viewer)
      per_turn = Hash.new { |hash, key| hash[key] = ParticipantFold.new }
      current = nil
      events.each do |event|
        projector.event(event).each do |out|
          current = out[:turn_id] if out[:type] == :turn_started
          per_turn[current].apply(out) if current
        end
      end
      expect(drawings.keys.map(&:to_s)).to match_array(turn_messages.keys)
      drawn = drawings.to_h do |turn_id, drawing|
        fold = ParticipantFold.new
        drawing[:events].each { |event| fold.apply(event.merge(type: event[:type].to_sym)) }
        [turn_id.to_s, fold.items]
      end
      expect(drawn.keys).to include(*known_drawing_diffs.keys)
      diffs = unexplained(drawn, per_turn.transform_values(&:items), known_drawing_diffs, drawing: true)
      expect(diffs).to be_empty, lambda {
        diffs.map { |id| "#{id}:\n  show #{normal(drawn[id], drawing: true).inspect}\n  fold #{normal(per_turn[id].items, drawing: true).inspect}" }.join("\n")
      }
    end
  end

  describe "(c) the snapshot/feed lag" do
    # Each turn's last event's index: a turn is finished before an attach
    # at +at+ when its end came before it.
    def ends = index_of(%w[turn_completed turn_canceled turn_failed])

    def starts = index_of(%w[turn_started])

    def index_of(types)
      events.each_index.select { |i| types.include?(events[i]["type"]) }.to_h { |i| [events[i]["turn_id"], i] }
    end

    it "shows each turn once from any attach point and any snapshot point after it" do
      turns = turn_messages
      order = turns.keys
      expect(ends.keys).to eq(order)
      (0..events.size).each do |attach|
        # Attach: the finished turns backfilled, the rest from a blind projector.
        projector = Samagotchi::ParticipantProjector.new(viewer)
        fold = ParticipantFold.new
        order.select { |id| ends[id] < attach }.each { |id| fold.complete(id, projector.turn_items(turns[id])) }
        # A turn running at the attach is owed its items at its end (the
        # audience knows it from the owner's snapshot under the same lock).
        running = order.find { |id| starts[id] < attach && attach <= ends[id] }
        fold.owe!(running) if running
        outputs = events.drop(attach).flat_map { |event| projector.event(event) }
        drive_outputs(fold, projector, outputs, turns)
        # The client's view: a snapshot after any of the audience's events,
        # then the events after it.
        replay = ParticipantFold.new
        order.select { |id| ends[id] < attach }.each { |id| replay.complete(id, projector.turn_items(turns[id])) }
        replay.owe!(running) if running
        snapshots = [replay.dup]
        outputs.each do |out|
          drive_outputs(replay, projector, [out], turns)
          snapshots << replay.dup
        end
        snapshots.each_with_index do |snapshot, read|
          client = drive_outputs(snapshot.dup, projector, outputs.drop(read), turns)
          expect(client.items).to eq(fold.items), "attach #{attach}, read #{read}"
          expect(client.turn_ids).to eq(order), "attach #{attach}, read #{read}: #{client.turn_ids.inspect}"
          prompts = client.items.select { |item| item[:role] == "user" && item[:turn_id] && !item[:merged] }.map { |item| item[:turn_id] }
          expect(prompts).to eq(order), "attach #{attach}, read #{read}: each turn's prompt once\n#{client.items.first(4).inspect}"
        end
        ParticipantStreamSession::KEY_TEXT.each { |leak| expect(JSON.generate(fold.items)).not_to include(leak), "attach #{attach}" }
      end
    end
  end
end
