# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/participant_drawings"
require "samagotchi/redact"
require "samagotchi/bridge/turn_ranges"
require "samagotchi/bridge/audience_text_guard"

# A participant's finished-turn drawings, made in the worker
# (the participant audience's projector, docs/internals/audiences.md): the
# session's drawing lines (Bridge::TurnDrawings.cover over the visible
# messages) each unfolded into its events as the participant may read
# them (ParticipantView.event; core's text guard after it withholds a
# private key block across a turn's text parts), its start's prompt the turn's own items' and its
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

  # The key guard is core's, after the drawing (Bridge::AudienceTextGuard#drawing).
  it "withholds a key block whose BEGIN line a card split over two text parts" do
    drawings = Samagotchi::Bridge::AudienceTextGuard.new(viewer: -> { viewer })
                                                    .drawing(described_class.for_range([line("t9", split_begin_parts)], range("t9", 1, 3),
                                                                                       [{ role: "user", content: "key?", turn_id: "t9" }], viewer))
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

  describe Samagotchi::ParticipantDrawings::Reader do
    let(:file) { File.join(root, "turn_drawings.jsonl") }
    let(:reader) { described_class.new(session_dir: root, cwd: root) }

    def turn(i) = [{ role: "user", content: "ask #{i}", turn_id: "t#{i}" }, { role: "model", content: "answer #{i}" }]

    def messages(count) = [{ role: "system", content: "s" }] + (1..count).flat_map { |i| turn(i) }

    # A turn's line as the Bridge writes it (its range, its ends' digests).
    def line_for(list, i)
      from = (2 * i) - 1
      Samagotchi::Bridge::TurnDrawings::Line.new(
        v: 1, turn_id: "t#{i}", kind: "completed", from: from, to: from + 2,
        from_digest: Samagotchi::Bridge::TurnDrawings.digest(list[from]),
        to_digest: Samagotchi::Bridge::TurnDrawings.digest(list[from + 1]),
        drawing: { "turn_id" => "t#{i}", "prompt" => "ask #{i}", "parts" => [{ "kind" => "text", "text" => "LINE #{i}", "iteration" => 1 }] },
        end: { "type" => "turn_completed" }
      )
    end

    def append(*lines) = File.open(file, "a") { |f| lines.each { |line| f.write("#{JSON.generate(line.to_h)}\n") } }

    def range(list, i) = Samagotchi::Bridge::TurnRanges.of(list).find { |r| r.id == "t#{i}" }

    it "covers the whole file at a backfill, a turn without a line made from its messages" do
      list = messages(3)
      append(line_for(list, 1), line_for(list, 3))
      lines = reader.all(list)
      expect(lines.map(&:turn_id)).to eq(%w[t1 t2 t3])
      expect(lines.values_at(0, 2).map { |line| line.drawing.dig("parts", 0, "text") }).to eq(["LINE 1", "LINE 3"])
      expect(JSON.generate(lines[1].drawing)).not_to include("LINE")
      expect(described_class.new(session_dir: File.join(root, "missing"), cwd: root).all(list).map(&:turn_id)).to eq(%w[t1 t2 t3])
    end

    # LOW1: a settle reads its turn's line, never the whole file again,
    # and makes visible only its turn's messages.
    it "reads at a settle only the lines appended since, and covers only its turn" do
      list = messages(200)
      append(*(1..200).map { |i| line_for(list, i) })
      reader.all(list)
      list = messages(201)
      added = line_for(list, 201)
      append(added)
      allow(Samagotchi::Bridge::TurnDrawings).to receive(:parse).and_call_original
      allow(Samagotchi::Bridge::TurnDrawings).to receive(:read).and_call_original
      allow(Samagotchi::Bridge::TurnDrawings).to receive(:cover).and_call_original
      allow(Samagotchi::ParticipantTurns).to receive(:visible).and_call_original
      lines = reader.for_range(list, range(list, 201))
      expect(lines.map(&:turn_id)).to eq(["t201"])
      expect(lines.first.drawing.dig("parts", 0, "text")).to eq("LINE 201")
      expect(Samagotchi::Bridge::TurnDrawings).to have_received(:parse).once.with(satisfy { |text| text.bytesize == "#{JSON.generate(added.to_h)}\n".bytesize })
      expect(Samagotchi::Bridge::TurnDrawings).not_to have_received(:read)
      expect(Samagotchi::Bridge::TurnDrawings).not_to have_received(:cover)
      expect(Samagotchi::ParticipantTurns).to have_received(:visible).once.with(satisfy { |part| part.size == 2 })
    end

    it "finds a turn's line the backfill already read (it ended between the attach and that read), and makes one with none" do
      list = messages(2)
      append(line_for(list, 1), line_for(list, 2))
      reader.all(messages(1))
      expect(reader.for_range(list, range(list, 2)).first.drawing.dig("parts", 0, "text")).to eq("LINE 2")
      list = messages(3)
      made = reader.for_range(list, range(list, 3))
      expect(made.map(&:turn_id)).to eq(["t3"])
      expect(JSON.generate(made.first.drawing)).not_to include("LINE")
    end
  end
end
