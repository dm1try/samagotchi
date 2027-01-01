# frozen_string_literal: true

require "spec_helper"
require "samagotchi/session_chain"
require "samagotchi/context_note"
require "samagotchi/turn_note"
require "tmpdir"
require_relative "support/pruned_anchor"

# SessionChain.resolve: `last:<anchor>` of a schedule's pruned chain.
RSpec.describe Samagotchi::SessionChain, ".resolve" do
  include PrunedAnchor

  it "resolves last:<anchor> to the schedule's head over the link a prune deleted" do
    Dir.mktmpdir("chain-resolve") do |root|
      dir = File.join(root, "sessions")
      chain = pruned_anchor_chain(dir)

      expect(described_class.resolve("last:#{chain.anchor}", state_dir: dir)).to eq(chain.head)
      expect(described_class.resolve("last:#{chain.anchor[0, 8]}", state_dir: dir)).to eq(chain.head)
      expect(described_class.resolve(chain.anchor, state_dir: dir)).to eq(chain.anchor)
      expect(described_class.next_of(chain.anchor, state_dir: dir)).to be_nil
    end
  end
end

# SessionChain.opener_for: the text web `continue →` prefills, derived from the chain.
RSpec.describe Samagotchi::SessionChain, ".opener_for" do
  def link(messages, continues: "11111111-2222-3333-4444-555555555555")
    Samagotchi::Session.new_session(mode: "assist", model_name: "main:m", working_directory: "/tmp").tap do |s|
      s.continues = continues
      s.messages = messages
    end
  end

  let(:note) do
    Samagotchi::ContextNote.message(note_id: "n1", text: "This session continues 11111111 …", source: described_class::NOTE_SOURCE)
  end
  let(:opener) { "You are the coordinator again: read the hand-off memory, check the queue, then list today's merges in order." }

  it "is the link's own opener when the link it continues was pruned by a schedule" do
    # keep_links pruning (docs/scheduling.md) deletes the older links, so the head
    # still names a session that is gone. The walks follow `continues` forward, so
    # nothing breaks; the page says "earlier links pruned" instead of linking to it.
    head = link([{ role: "user", content: "Audit the queue", turn_id: "t1" }],
                continues: "00000000-0000-0000-0000-000000000000")
    expect(described_class.opener_for(head)).to eq("Audit the queue")
  end

  it "is nil for a chain's first link: its first message is the task, not an opener" do
    expect(described_class.opener_for(link([{ role: "user", content: "fix X", turn_id: "t1" }], continues: nil))).to be_nil
  end

  it "is a link's first typed message, in full (longer than the 80-char preview) and stripped" do
    messages = [{ role: "system", content: "prompt" }, note,
                { role: "user", content: "  #{opener}\n", turn_id: "t1" }, { role: "assistant", content: "ok" },
                { role: "user", content: "later", turn_id: "t2" }]
    expect(opener.length).to be > 80
    expect(described_class.opener_for(link(messages))).to eq(opener)
  end

  it "is nil for a link with only the chain's note (continued before its first turn)" do
    expect(described_class.opener_for(link([note]))).to be_nil
  end

  it "skips a !shell line stored before the typed opener" do
    messages = [note, { role: "user", content: "!(ls)\nREADME.md" }, { role: "user", content: opener, turn_id: "t1" }]
    expect(described_class.opener_for(link(messages))).to eq(opener)
  end

  it "takes a checkpointed prompt without a turn_id, and skips messages with a kind or no text" do
    messages = [{ role: "user", kind: "steer", content: "a steer", turn_id: "t0" },
                { role: "user", content: [{ type: "text", text: "parts" }] }, { role: "user", content: "  " },
                { role: "user", content: opener }]
    expect(described_class.opener_for(link(messages))).to eq(opener)
  end
end

RSpec.describe Samagotchi::SessionChain, ".note_text" do
  def previous_with(messages, dir)
    Samagotchi::Session.new_session(mode: "assist", model_name: "main:m", working_directory: "/tmp").tap do |session|
      session.messages = messages
      session.save(state_dir: dir)
    end
  end

  def carry(previous, dir, recap: { text: "Recap" })
    described_class.note_text(previous, recap: recap, state_dir: dir)
  end

  it "puts a failed tail between the recap and the last answer, without its system frame" do
    Dir.mktmpdir("chain-failed-note") do |dir|
      failed = Samagotchi::TurnNote.failed("too long", restored: true, steps: 2, files: %w[a])
      previous = previous_with([{ role: "assistant", content: "old answer" }, failed], dir)
      text = carry(previous, dir)

      expect(text).to include("Recap", "the previous turn failed after 2 tool steps", "Files written or edited: a.",
                              "Its last answer:\nold answer")
      expect(text).not_to include("[SYSTEM: ")
      expect(text.index("Recap")).to be < text.index("the previous turn failed")
      expect(text.index("the previous turn failed")).to be < text.index("Its last answer:")
    end
  end

  it "carries a failed tail even when the last answer is disabled" do
    Dir.mktmpdir("chain-failed-note-setting") do |dir|
      failed = Samagotchi::TurnNote.failed("too long", restored: true, steps: 2, files: %w[a])
      previous = previous_with([{ role: "assistant", content: "old answer" }, failed], dir)
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("session.carry_last_answer").and_return(false)
      text = carry(previous, dir)

      expect(text).to include("the previous turn failed after 2 tool steps", "Files written or edited: a.")
      expect(text).not_to include("Its last answer:")
    end
  end

  it "leaves the carry note unchanged without a failed tail" do
    Dir.mktmpdir("chain-no-failed-note") do |dir|
      previous = previous_with([{ role: "assistant", content: "old answer" }], dir)
      text = carry(previous, dir)

      expect(text).to include("Recap", "Its last answer:\nold answer")
      expect(text).not_to include("the previous turn failed")
    end
  end

  it "keeps the note within the inbox limit and never raises on an unreadable session" do
    Dir.mktmpdir("chain-failed-note-limit") do |dir|
      failed = Samagotchi::TurnNote.failed("x" * 20_000, restored: true, steps: 1)
      previous = previous_with([failed], dir)
      text = carry(previous, dir, recap: { text: "r" * 8000 })
      expect(text.bytesize).to be <= Samagotchi::SessionInbox::NOTE_MAX_BYTES

      allow(Samagotchi::Session).to receive(:load).and_raise(Errno::EACCES)
      allow(Samagotchi::Log).to receive(:warn)
      expect { carry(previous, dir) }.not_to raise_error
    end
  end
end
