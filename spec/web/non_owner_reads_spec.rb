# frozen_string_literal: true

require "samagotchi/web/non_owner_reads"

# What chi web hands a participant outside their audience: each an allowlist,
# redacted (docs/internals/participants.md, What a participant sees).
RSpec.describe Samagotchi::Web::NonOwnerReads do
  let(:viewer) { Samagotchi::Redact::Viewer.new(author: "p:p_1", cwd: "/home/o/proj", home: "/home/o", secrets: ["OWNERTOKEN123"]) }

  describe ".verdicts" do
    it "filters persisted verdict cards through the same narrow allowlist" do
      records = [{
        anchor: { turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "claim" },
        verdict: "confirmed", reason: "supported", by: "p:p_2",
        check_turn_id: "123e4567-e89b-12d3-a456-426614174001", at: "now", private: "secret"
      }]

      expect(described_class.verdicts(records, viewer)).to eq([{
        "anchor" => { "turn_id" => "123e4567-e89b-12d3-a456-426614174000", "quote" => "claim" },
        "verdict" => "confirmed", "reason" => "supported", "by" => "p:p_2",
        "check_turn_id" => "123e4567-e89b-12d3-a456-426614174001"
      }])
    end
  end

  describe ".reply" do
    # MED 5: a wait or ask reply carries one text. An END line with no BEGIN
    # before it means the block opened in a text the reply never saw (split
    # across steps): withhold that head, fail closed. A whole block is left to
    # Redact.
    it "withholds the head of an orphan private key block" do
      expect(described_class.reply("KEYBODY\n-----END RSA PRIVATE KEY-----\nafter", viewer)).to eq("[redacted]\nafter")
    end

    it "leaves a whole private key block in the reply to Redact" do
      expect(described_class.reply("Here:\n-----BEGIN RSA PRIVATE KEY-----\nQUJD\n-----END RSA PRIVATE KEY-----\nafter", viewer))
        .to eq("Here:\n[redacted]\nafter")
    end

    it "withholds an orphan PGP block's head too" do
      expect(described_class.reply("PGPBDY\n-----END PGP PRIVATE KEY BLOCK-----\nx", viewer)).to eq("[redacted]\nx")
    end
  end

  describe ".visible_raw" do
    it "drops a cut-off thought or tool call and what came before a bare close; closed blocks stay for the rows" do
      vr = ->(text) { described_class.visible_raw(text) }
      expect(vr.call("Let me look.\n<tool_call>\n{\"name\":\"execute\",\"arguments\":{\"command\":\"cat SECRET\"}}")).to eq("Let me look.\n")
      expect(vr.call("ok <|tool_call>call:execute{command:cat SECRET}")).to eq("ok ")
      expect(vr.call("<think>SECRET plan")).to eq("")
      expect(vr.call("SECRET plan</think>\n\nThe answer.")).to eq("\n\nThe answer.")
      # Gemma's open thought channel runs to the end as one block (GEMMA_THOUGHT_RE): the display strips it.
      expect(Samagotchi::OutputFormatter.strip_markup(vr.call("ok <|channel>thought SECRET"))).to eq("ok")
      closed = "<think>a</think>Reading.<tool_call>{\"name\":\"read\"}</tool_call>"
      expect(vr.call(closed)).to eq(closed)
    end
  end
end
