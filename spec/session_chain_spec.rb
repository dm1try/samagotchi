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
