# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/participant_drawings"
require "samagotchi/redact"
require "samagotchi/bridge/turn_ranges"

# A participant's finished-turn drawings, made in the worker
# (ParticipantAudience's projector, docs/internals/audiences.md): the
# session's drawing lines (Bridge::TurnDrawings.cover over the visible
# messages) each unfolded into its events as the participant may read
# them (ParticipantView.event, a private key block withheld across a
# turn's text parts), its start's prompt the turn's own items' and its
# end filtered.
RSpec.describe Samagotchi::ParticipantDrawings do
  let(:root) { File.realpath(Dir.mktmpdir("participant-drawings")) }
  let(:viewer) { Samagotchi::Redact::Viewer.new(author: "p:abc", cwd: root) }

  after { FileUtils.remove_entry(root) }

  def line(turn_id, parts, from: 1, to: 3, end_event: { "type" => "turn_completed", "duration_ms" => 12 })
    Samagotchi::Bridge::TurnDrawings::Line.new(v: 1, turn_id: turn_id, kind: "completed", from: from, to: to, from_digest: "",
                                               to_digest: "", drawing: { "turn_id" => turn_id, "prompt" => "OWNER-PROMPT",
                                                                         "parts" => parts }, end: end_event)
  end

  def range(id, from, to) = Samagotchi::Bridge::TurnRanges::Range.new(from: from, to: to, id: id, turn_id: id, opening: from)

  # A card mid-generation starts a new text part, which can cut the BEGIN
  # line itself in two: the guard judges a text's first line joined to the
  # last text's unfinished one, so the block's body is withheld still.
  def split_begin_parts
    [{ "kind" => "text", "text" => "Here:\n-----BEGIN RSA PRIV", "iteration" => 1 },
     { "kind" => "card", "id" => "c1", "event" => { "type" => "card", "id" => "c1", "title" => "A NOTE" } },
     { "kind" => "text", "text" => "ATE KEY-----\nQUJDREstd\n-----END RSA PRIVATE KEY-----\ndone", "iteration" => 1 }]
  end

  it "withholds a key block whose BEGIN line a card split over two text parts" do
    drawings = described_class.for_range([line("t9", split_begin_parts)], range("t9", 1, 3),
                                         [{ role: "user", content: "key?", turn_id: "t9" }], viewer)
    events = drawings["t9"][:events]
    text = events.select { |event| event["type"] == "generation_chunk" }.sum("") { |event| event["text"] }
    expect(text).to end_with("[redacted]\ndone")
    expect(JSON.generate(drawings)).not_to include("QUJD", "A NOTE")
  end

  it "starts with the turn's own prompt from its items, ends filtered, and keeps only the lines within the range" do
    lines = [line("t0", [], from: 0, to: 1), line("t1", [], end_event: { "type" => "turn_failed", "duration_ms" => 5,
                                                                         "message" => "HOST-PATH", "kept_steps" => 1 }),
             line("t2", [], from: 3, to: 5)]
    drawings = described_class.for_range(lines, range("t1", 1, 3), [{ "role" => "user", "content" => "shown", "turn_id" => "t1" }],
                                         viewer)
    expect(drawings.keys).to eq(["t1"])
    expect(drawings["t1"][:events].first).to include("type" => "turn_started", "prompt" => "shown")
    expect(drawings["t1"][:end]).to eq("type" => "turn_failed", "turn_id" => "t1", "duration_ms" => 5, "kept_steps" => 1)
    expect(JSON.generate(drawings)).not_to include("OWNER-PROMPT", "HOST-PATH")
  end

  it "starts an automatic turn (no person's prompt in its items) with none" do
    drawings = described_class.for_range([line("t1", [])], range("t1", 1, 3),
                                         [{ role: "user", content: "", turn_id: "t1", automatic: true }], viewer)
    expect(drawings["t1"][:events].first).to include("type" => "turn_started", "automatic" => true)
    expect(drawings["t1"][:events].first).not_to have_key("prompt")
  end

  it "covers the session's messages from its drawing file, a turn without a line made from its messages" do
    messages = [{ role: "system", content: "s" }, { role: "user", content: "hi", turn_id: "t1" },
                { role: "model", content: "hello" }]
    lines = described_class.lines(root, messages, cwd: root)
    expect(lines.map(&:turn_id)).to eq(["t1"])
    expect(described_class.lines(File.join(root, "missing"), messages, cwd: root).map(&:turn_id)).to eq(["t1"])
  end
end
