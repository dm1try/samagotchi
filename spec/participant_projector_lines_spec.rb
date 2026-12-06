# frozen_string_literal: true

require "spec_helper"
require "json"
require "samagotchi/participant_projector"

# The projector's line, key-block and blind logic (what the participant
# audience streams; docs/internals/participants.md, What a participant
# sees), event by event: ported from chi web's former frame filter, whose
# frame-level cases (chunk splits, pings, ids, frames that don't parse) went
# with it: the audience's events reach the projector as values.
RSpec.describe Samagotchi::ParticipantProjector, "lines, key blocks and blind" do
  # The line logic's examples watch from a turn's start (blind: false); an
  # audience's projector starts blind (the "blind" examples below).
  subject(:projector) { described_class.new(viewer, blind: false) }

  let(:viewer) { Samagotchi::Redact::Viewer.new(author: "p:p_1", cwd: "/p") }

  def feed(target, *events) = events.flat_map { |event| target.event(JSON.parse(JSON.generate(event))) }

  def texts(out) = out.select { |e| e[:type] == :generation_chunk }.sum("") { |e| e[:text] }

  def types(out) = out.map { |e| e[:type].to_s }

  it "names a dequeued turn the viewer's own once it sent its enqueue as theirs, or the caller says it is" do
    known = described_class.new(viewer, own_enqueued: ->(id) { id == "old" })
    out = feed(known, { type: "turn_enqueued", enqueued_id: "e1", client_id: "participant:p_1", prompt: "go", author: "p:p_1" },
               { type: "turn_dequeued", enqueued_id: "e1", client_id: "participant:p_1" },
               { type: "turn_dequeued", enqueued_id: "old" }, { type: "turn_dequeued", enqueued_id: "someone-else" })
    expect(out.drop(1)).to eq([{ type: :turn_dequeued, enqueued_id: "e1" }, { type: :turn_dequeued, enqueued_id: "old" },
                               { type: :turn_dequeued }])
  end

  it "gives a snapshot bare: no last_turn_drawing, no messages" do
    snapshot = { type: "snapshot", snapshot: { messages: [{ role: "user", content: "secret" }],
                                               last_turn_drawing: { drawing: { parts: [{ kind: "tool", output: "SECRET OUTPUT" }] }, end: {} } } }
    expect(feed(projector, snapshot)).to eq([{ type: :snapshot }])
  end

  it "rebuilds shown events from the filtered event and drops the rest" do
    out = feed(projector, { type: "generation_chunk", text: "Hi\n", thinking: "secret" },
               { type: "tool_call_completed", output: "SECRET OUTPUT", iteration: 1, call_index: 0 },
               { type: "used_memories_updated", names: ["secret-memory"] }, { type: "brand_new", text: "leak" })
    expect(out).to eq([{ type: :generation_chunk, text: "Hi\n" }, { type: :tool_call_completed, iteration: 1, call_index: 0 }])
  end

  it "sends the reply by whole lines, so a secret split over chunks is redacted as one" do
    out = feed(projector, { type: "generation_chunk", text: "token ghp_ABCDEFGHIJ" },
               { type: "generation_chunk", text: "KLMNOPQRSTUVWXYZ0123 done\n" })
    expect(texts(out)).to eq("token [redacted] done\n")
  end

  # +text+ streamed in chunks of +size+ characters, then the turn's end: the reply text the participant got.
  def streamed(text, size)
    watching = described_class.new(viewer, blind: false)
    chunks = text.chars.each_slice(size).map { |chars| { type: "generation_chunk", text: chars.join } }
    texts(feed(watching, *chunks, { type: "turn_completed" }))
  end

  {
    "password: hunter2supersecret" => "hunter2supersecret",
    "Authorization: Bearer abcDEF123valuexyz" => "abcDEF123valuexyz",
    "api_key = 'qwertyQWERTY0987'" => "qwertyQWERTY0987",
    "X-Chi-Bridge: 0123456789abcdef0123" => "0123456789abcdef",
    "#code=chc_abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ" => "abcdefghijklmnop",
    "sk-ant-abcdefghijklmnopqrstuvwxyz0123" => "abcdefghijklmnop",
    "-----BEGIN RSA PRIVATE KEY-----\nKEYBODYKEYBODY\n-----END RSA PRIVATE KEY-----" => "KEYBODY"
  }.each do |secret, value|
    it "never splits #{secret.lines.first.strip} at a length cut, wherever the line puts it (400 or 1600 characters)" do
      filler = "lorem ipsum dolor sit amet " * 70
      (360..440).each do |at|
        [1, 7].each do |size|
          got = streamed("#{filler[0, at]} #{secret} and more words\n", size)
          expect(got).not_to include(value), "spaced, at #{at}, chunks of #{size}: #{got[-120..].inspect}"
          expect(got).to include("[redacted]")
        end
      end
      (1580..1620).step(4).each do |at|
        got = streamed("#{"x" * at}/#{secret} more\n", 5)
        expect(got).not_to include(value), "unbroken, at #{at}: #{got[-120..].inspect}"
      end
    end
  end

  it "withholds a private key block streamed over several chunks, from its BEGIN line to its END line" do
    out = feed(projector, { type: "generation_chunk", text: "Here:\n-----BEGIN OPENSSH PRIVATE KEY-----\nb3Blb" },
               { type: "generation_chunk", text: "nNzaC1rZXk\nAAAA\n-----END OPENSSH PRIVATE KEY-----\nafter\n" })
    expect(texts(out)).to eq("Here:\n[redacted]\nafter\n")
  end

  it "withholds the next key block when its BEGIN shares a line with the last one's END" do
    out = feed(projector, { type: "generation_chunk", text: "-----BEGIN EC PRIVATE KEY-----\nONE\n-----END EC PRIVATE KEY----- and " },
               { type: "generation_chunk", text: "-----BEGIN EC PRIVATE KEY-----\nTWO\n" },
               { type: "generation_chunk", text: "-----END EC PRIVATE KEY-----\nafter\n" })
    expect(texts(out)).to eq("[redacted]\nafter\n")
  end

  # A key block the turn never closed is withheld to the turn's end (fail
  # closed), not to the stream's: the next turn's reply is sent.
  it "withholds an unclosed private key block to its turn's end, and sends the next turn's reply" do
    out = feed(projector, { type: "turn_started", prompt: "go" },
               { type: "generation_chunk", text: "Here:\n-----BEGIN RSA PRIVATE KEY-----\nMIIE\n" },
               { type: "generation_chunk", text: "still the key\n" }, { type: "turn_completed" })
    expect(texts(out)).to eq("Here:\n[redacted]\n")
    out = feed(projector, { type: "turn_started", prompt: "again" }, { type: "generation_chunk", text: "A new reply\n" },
               { type: "turn_completed" })
    expect(texts(out)).to eq("A new reply\n")
  end

  it "withholds a PGP private key block streamed over several chunks" do
    out = feed(projector, { type: "turn_started", prompt: "go" },
               { type: "generation_chunk", text: "-----BEGIN PGP PRIVATE KEY BLOCK-----\nPGPBODY\n" },
               { type: "generation_chunk", text: "-----END PGP PRIVATE KEY BLOCK-----\nafter\n" }, { type: "turn_completed" })
    expect(texts(out)).to eq("[redacted]\nafter\n")
  end

  # A voided step that opened a key block keeps it open (fail closed): the
  # restarted text is withheld, so the turn's end asks for a re-read.
  it "re-reads at the turn's end when a restarted step's text is withheld behind a voided key block" do
    out = feed(projector, { type: "turn_started", prompt: "go" },
               { type: "generation_chunk", text: "-----BEGIN RSA PRIVATE KEY-----\nQUJD\n", iteration: 1 },
               { type: "generation_retrying", restarted: true, iteration: 1 },
               { type: "generation_chunk", text: "A fresh answer\n", iteration: 1 }, { type: "turn_completed" })
    expect(texts(out)).not_to include("QUJD")
    expect(out.last).to eq(described_class::RESYNC)
  end

  it "sends the held rest of a line before a tool row or the turn's end, and drops it at a restarted step" do
    out = feed(projector, { type: "generation_chunk", text: "Let me look", iteration: 1 },
               { type: "tool_call_started", tool: "read", iteration: 1, call_index: 0 })
    expect(types(out)).to eq(%w[generation_chunk tool_call_started])
    expect(texts(out)).to eq("Let me look")
    out = feed(projector, { type: "generation_chunk", text: "void", iteration: 2 },
               { type: "generation_retrying", restarted: true, iteration: 2 },
               { type: "generation_chunk", text: "Done", iteration: 2 }, { type: "turn_completed" })
    expect(texts(out)).to eq("Done")
    expect(types(out).last(2)).to eq(%w[generation_chunk turn_completed])
  end

  # Blind: where the projector can't know whether the text is inside a key
  # block (a BEGIN line may have streamed before it saw it), every reply
  # chunk is withheld to the next turn boundary, and a turn whose text was
  # withheld ends with a bare reset (RESYNC).
  describe "blind" do
    subject(:joined) { described_class.new(viewer) }

    it "withholds a turn joined inside a key block to the turn's end, then asks for a re-read" do
      out = feed(joined, { type: "generation_chunk", text: "nNzaC1rZXk\nAAAA\n" },
                 { type: "generation_chunk", text: "-----END OPENSSH PRIVATE KEY-----\nafter\n" }, { type: "turn_completed" })
      expect(texts(out)).to eq("")
      expect(types(out)).to eq(%w[turn_completed reset])
    end

    it "withholds a turn joined outside any key block the same, and watches the next turn" do
      out = feed(joined, { type: "generation_chunk", text: "plain reply\n" },
                 { type: "tool_call_started", tool: "read", iteration: 1, call_index: 0 },
                 { type: "generation_chunk", text: "more\n" }, { type: "turn_canceled" })
      expect(texts(out)).to eq("")
      expect(types(out)).to eq(%w[tool_call_started turn_canceled reset])
      out = feed(joined, { type: "turn_started", prompt: "again" }, { type: "generation_chunk", text: "A new reply\n" },
                 { type: "turn_completed" })
      expect(texts(out)).to eq("A new reply\n")
      expect(types(out)).to eq(%w[turn_started generation_chunk turn_completed])
    end

    it "sends a turn that starts after the join, with no re-read" do
      out = feed(joined, { type: "context_status", used: 1 }, { type: "turn_started", prompt: "go" },
                 { type: "generation_chunk", text: "Here:\n-----BEGIN RSA PRIVATE KEY-----\nMIIE\n" },
                 { type: "generation_chunk", text: "-----END RSA PRIVATE KEY-----\nafter\n" }, { type: "turn_completed" })
      expect(texts(out)).to eq("Here:\n[redacted]\nafter\n")
      expect(types(out)).not_to include("reset")
    end

    it "goes blind at a reset mid-turn: the held line unsent, the rest of the turn withheld" do
      out = feed(projector, { type: "turn_started", prompt: "go" },
                 { type: "generation_chunk", text: "Seen line\nHere: -----BEGIN RSA PRIV" }, { type: "reset" },
                 { type: "generation_chunk", text: "ATE KEY-----\nQUJD\n-----END RSA PRIVATE KEY-----\nafter\n" },
                 { type: "turn_completed" })
      expect(texts(out)).to eq("Seen line\n")
      expect(types(out)).to eq(%w[turn_started generation_chunk reset turn_completed reset])
      %w[QUJD RSA PRIV after].each { |leak| expect(texts(out)).not_to include(leak), leak }
    end

    it "goes blind at a snapshot too" do
      out = feed(projector, { type: "snapshot", snapshot: { current_turn: { parts: [{ kind: "text", text: "x" }] } } },
                 { type: "generation_chunk", text: "QUJD\n" }, { type: "turn_completed" })
      expect(texts(out)).to eq("")
      expect(types(out)).to eq(%w[snapshot turn_completed reset])
    end
  end
end
