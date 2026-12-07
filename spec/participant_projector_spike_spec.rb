# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "rack/mock"

require "samagotchi/web/app"
require "samagotchi/grants"
require "samagotchi/participants"
require_relative "support/participants_bundle"
require "samagotchi/participant_turns"
require "samagotchi/participant_drawings"
require "samagotchi/bridge/turn_ranges"
require_relative "support/participant_stream_session"
require_relative "support/participant_view_backfill"
require_relative "support/participant_chain"

# The audience streams plan's P0 spikes (a participant audience fed by the
# worker, its snapshot a fold of its own events), over the recorded session
# (ParticipantStreamSession):
# (b) a fold built from the projector's events, each turn settled at its
#     end from that turn's own messages (the participant audience's
#     settle: ParticipantTurns, #turn_items), gives today's participant
#     show (its messages; each finished turn's live drawing, unsettled, but
#     for the differences named in #known_drawing_diffs);
# (c) the snapshot/feed lag: an audience attached at any point (finished
#     turns backfilled by #turn_items, every turn settled at its end) and
#     read at any later point (the fold's snapshot, then the rest of its
#     events) shows every turn exactly once.
# Spike (a) is spec/web/participant_stream_golden_spec.rb; (d) is
# the text guard's cost, a script retired once that guard became core's.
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

  # The participant's show with no worker: their view on disk, as the
  # worker's backfill wrote it from each turn's own messages (ParticipantTurns).
  def show
    ParticipantViewBackfill.write(session, issued.grant.id, state_dir: state_dir, secrets: app.send(:owner_secrets))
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
    raw = Samagotchi::ParticipantTurns.visible(session.messages)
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

  # Each turn's display messages built from its own saved messages, as the
  # worker's audience reads a turn at its end (ParticipantTurns), by turn id.
  def own_turns
    raw = session.messages
    Samagotchi::Bridge::TurnRanges.of(raw).to_h do |range|
      [range.id, Samagotchi::ParticipantTurns.display(raw[range.range], cwd: session.working_directory)]
    end
  end

  # Feeds +events+ through a projector into a fold.
  def drive(projector, fold, events, turns) = drive_outputs(fold, projector, events.flat_map { |event| projector.event(event) }, turns)

  # Applies the projector's +outputs+ to +fold+; every turn is settled at
  # its end from #turn_items over that turn's own messages (the audience's
  # settle).
  def drive_outputs(fold, projector, outputs, turns)
    outputs.each do |out|
      fold.apply(out)
      next unless ParticipantsBundle.fold_class::TURN_ENDS.include?(out[:type])

      fold.settle(out[:turn_id], projector.turn_items(turns.fetch(out[:turn_id])))
    end
    fold
  end

  # What a stream's events can't give that the show does, by turn: none
  # once each turn is settled from its messages (a person's merged line, a
  # hard-cut line both come back whole). Methods, not constants: a
  # constant in a describe block is top-level, beside every other spec's.
  def known_diffs = {}

  # The drawings (a live line's events, KeyGuard per event, no line
  # holding) against the projector's events, unsettled: the hard cut (no
  # safe cut in MAX_HELD * 4): the stream sends the line's last unbroken run
  # (with the rest of its line) as [redacted] (fail closed); the show's
  # drawing is whole and Redact finds no secret in it.
  def known_drawing_diffs
    {
      "turn-long" => lambda { |items|
        run = /^\S{#{Samagotchi::Bridge::AudienceTextGuard::MAX_HELD * 4},}.*$/
        items.map { |item| item[:role] == "assistant" ? item.merge(content: item[:content].gsub(run, Samagotchi::Redact::MARK)) : item }
      }
    }
  end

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
      fold = drive(ParticipantChain.new(viewer), ParticipantsBundle.fold_class.new, events, own_turns)
      shown = body[:messages].map { |item| comparable(item) }
      by_turn = ->(items) { items.slice_before { |item| item[:role] == "user" && item[:turn_id] && !item[:merged] }.to_h { |t| [t.first[:turn_id], t] } }
      want = by_turn.call(shown)
      got = by_turn.call(fold.items)
      expect(got.keys).to eq(want.keys)
      diffs = unexplained(want, got, known_diffs)
      expect(diffs).to be_empty, lambda {
        diffs.map { |id| "#{id}:\n  show #{want[id].inspect}\n  fold #{got[id].inspect}" }.join("\n")
      }
      expect(fold.state.slice(:status, :waiting, :current_turn)).to eq(status: "idle", waiting: nil, current_turn: nil)
    end

    # The show's viewer.waiting_for_owner (ParticipantShow#participant_waiting:
    # the running turn's pending question's kind) from the fold's state.
    it "folds the state the show reads: running, and what it waits for the owner on" do
      asked = events.index { |event| event["type"] == "question_requested" }
      fold = drive(ParticipantChain.new(viewer), ParticipantsBundle.fold_class.new, events.first(asked + 1), own_turns)
      kind = Samagotchi::Web::ParticipantView.waiting_kind(events[asked]["pending_question"])
      expect(fold.state.slice(:status, :waiting)).to eq(status: "running", waiting: kind)
      fold = drive(ParticipantChain.new(viewer), fold, events.first(asked + 2).drop(asked + 1), own_turns)
      expect(fold.state.slice(:status, :waiting)).to eq(status: "running", waiting: nil)
    end

    # The drawings a live session's lines hold (TurnAccumulator's fold of
    # the turn, Bridge::TurnDrawings#append), as the participant audience
    # draws them (ParticipantDrawings.drawing, each turn's prompt the
    # show's), for the turns the show's prompts open: the recorded session
    # has no lines on disk (the show above makes its drawings from the
    # messages).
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
      shown = JSON.parse(JSON.generate(messages))
      opened = shown.filter_map { |item| item["turn_id"] if item["role"] == "user" && item["turn_id"] }
      prompts = Samagotchi::ParticipantDrawings.prompts(shown)
      drawings = lines.select { |l| opened.include?(l.turn_id) }.to_h do |l|
        [l.turn_id, Samagotchi::ParticipantDrawings.drawing(l, prompts[l.turn_id.to_s], viewer)]
      end
      # Core's text guard after it, as the audience runs it.
      drawings = Samagotchi::Bridge::AudienceTextGuard.new(viewer: -> { viewer }).drawing(drawings)
      JSON.parse(JSON.generate(drawings), symbolize_names: true)
    end

    it "gives each finished turn's live drawing as the show's, folded the same, but the known differences" do
      drawings = live_drawings(show[:messages])
      projector = ParticipantChain.new(viewer)
      per_turn = Hash.new { |hash, key| hash[key] = ParticipantsBundle.fold_class.new }
      current = nil
      events.each do |event|
        projector.event(event).each do |out|
          current = out[:turn_id] if out[:type] == :turn_started
          per_turn[current].apply(out) if current
        end
      end
      expect(drawings.keys.map(&:to_s)).to match_array(turn_messages.keys)
      drawn = drawings.to_h do |turn_id, drawing|
        fold = ParticipantsBundle.fold_class.new
        # Its end too: the fold's items are its finished turns.
        [*drawing[:events], drawing[:end]].each { |event| fold.apply(event.merge(type: event[:type].to_sym)) }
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
      turns = own_turns
      order = turns.keys
      expect(ends.keys).to eq(order)
      (0..events.size).each do |attach|
        # Attach: the finished turns backfilled, the rest from a blind projector.
        projector = ParticipantChain.new(viewer)
        fold = ParticipantsBundle.fold_class.new
        order.select { |id| ends[id] < attach }.each { |id| fold.settle(id, projector.turn_items(turns[id])) }
        # A turn running at the attach is settled at its end, as every turn.
        outputs = events.drop(attach).flat_map { |event| projector.event(event) }
        drive_outputs(fold, projector, outputs, turns)
        # The client's view: a snapshot after any of the audience's events,
        # then the events after it.
        replay = ParticipantsBundle.fold_class.new
        order.select { |id| ends[id] < attach }.each { |id| replay.settle(id, projector.turn_items(turns[id])) }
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
