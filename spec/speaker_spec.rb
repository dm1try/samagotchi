# frozen_string_literal: true

require "open3"
require "rbconfig"
require "samagotchi/speaker"
require "samagotchi/steer"
require "support/speaker_fixtures"

RSpec.describe Samagotchi::Speaker do
  # Speaker.of per fixture: one row of its table each (the table's order).
  SPEAKER_OF = {
    "not a hash" => nil,
    # A participant's by author, any kind; by a participant source.
    "participant prompt" => :participant,
    "participant prompt, no name (reloaded)" => :participant,
    "participant input" => :participant,
    "participant steer" => :participant,
    "participant source, no author" => :participant,
    "participant client source" => :participant,
    # chi's lines in the user's place.
    "recovery" => :chi,
    "shell line" => :chi,
    "continue reason line" => :chi,
    # A steer: no source, "" or "user" the owner's; a named sender's; any other a plugin's.
    "steer, no source" => :owner,
    "steer, empty source" => :owner,
    "steer, user source (reloaded)" => :owner,
    "steer, parent agent" => :sender,
    "steer, chi send" => :sender,
    "steer, agent" => :sender,
    "steer, session" => :sender,
    "steer, automatic" => :sender,
    "steer, plugin" => :plugin,
    "steer, plugin_send" => :plugin,
    # An input: no source the owner's; plugin_send a plugin's; any other source a sender's.
    "input, no source" => :owner,
    "input, empty source" => :owner,
    "input, turn start" => :owner,
    "mid-turn input typed as !(" => :owner,
    "input, plugin_send" => :plugin,
    "input, delegate report" => :sender,
    "input, chi send" => :sender,
    "input, agent (reloaded)" => :sender,
    "input, automatic" => :sender,
    "input, unknown source" => :sender,
    # No kind: the same, by source.
    "owner prompt" => :owner,
    "owner prompt (reloaded)" => :owner,
    "owner prompt, author owner" => :owner,
    "owner prompt, reply line" => :owner,
    "shell-looking prompt with a turn id" => :owner,
    "opener, plugin_send" => :plugin,
    "opener, agent" => :sender,
    "opener, session (reloaded)" => :sender,
    # Any other kind of user line: chi's.
    "user note" => :chi,
    "user reminder" => :chi,
    "objectives note" => :chi,
    # Other roles.
    "system note" => :chi,
    "system turn start" => :chi,
    "model answer" => :model,
    "assistant answer (reloaded)" => :model,
    "tool response" => :tool,
    "tool (reloaded)" => :tool,
    "unknown role" => :chi,
    "no role" => :chi
  }.freeze

  SPEAKER_OF.each do |label, speaker|
    it "reads #{label} as #{speaker.inspect}" do
      expect(described_class.of(SpeakerFixtures::MESSAGES.fetch(label))).to eq(speaker)
    end
  end

  it "has a row for every fixture" do
    expect(SPEAKER_OF.keys).to match_array(SpeakerFixtures::MESSAGES.keys)
  end

  it "takes an author over a sender's source" do
    expect(described_class.of({ role: "user", kind: "input", source: "chi_send", author: "p:x" })).to eq(:participant)
    expect(described_class.of({ role: "user", kind: "steer", source: "check-in", author: "owner" }))
      .to eq(:plugin)
  end

  it "takes the owner's words another session passed on for a sender's, so nothing reads them as typed here" do
    opener = { "role" => "user", "turn_id" => "t", "source" => "forward:ab12cd34", "client_id" => "forward:ab12cd34", "content" => "x" }
    saved = Samagotchi::SessionMessages.symbolize(opener)
    expect([described_class.of(saved), described_class.of(saved.merge(kind: "steer"))]).to eq(%i[sender sender])
  end

  it "takes a kind-less line with an opening_id for chi's only when it has no turn_id" do
    line = { role: "user", content: "x", opening_id: "o-1" }
    expect(described_class.of(line)).to eq(:chi)
    expect(described_class.of(line.merge(turn_id: "t-1"))).to eq(:owner)
  end

  describe ".closed_sender?" do
    it "is any sender the owner didn't type in a chi screen, by its client id" do
      %w[agent:claude session:ab12cd34 cli:send plugin delegate:ab12cd34 system:schedule:s1 child:ab12cd34 webby]
        .each { |client_id| expect(described_class.closed_sender?(client_id)).to be(true), client_id }
    end

    it "is not the owner's, a participant's, a first prompt's, a forward's (the owner's words) or none" do
      [nil, "web:tab", "tui:42", "participant:g1", "spawn:first", "forward:ab12cd34"].each do |client_id|
        expect(described_class.closed_sender?(client_id)).to be(false), client_id.inspect
      end
    end
  end

  describe ".agent_opening?" do
    it "is a turn's opening from a closed sender, by its client id, not its merged lines" do
      expect(described_class.agent_opening?({ role: "user", content: "x", turn_id: "t", client_id: "agent:claude" })).to be(true)
      expect(described_class.agent_opening?({ role: "user", content: "x", turn_id: "t",
                                              client_id: "system:schedule:s1" })).to be(true)
      merged = described_class.agent_opening?({ role: "user", content: "x", kind: "input", source: "agent:codex",
                                                client_id: "agent:codex" })
      expect(merged).to be(false)
      expect(described_class.agent_opening?({ role: "user", content: "x", turn_id: "t" })).to be(false)
      expect(described_class.agent_opening?({ role: "model", content: "x", client_id: "agent:claude" })).to be(false)
      expect(described_class.agent_opening?(nil)).to be(false)
    end

    it "never reads a saved source: an opening saved without a client id is open" do
      [{ role: "user", content: "x", turn_id: "t", source: "session:ab" },
       { role: "user", content: "x", turn_id: "t", source: "participant", author: "p:g1" },
       { role: "user", content: "x", turn_id: "t", source: "chi_send" }].each do |message|
        expect(described_class.agent_opening?(message)).to be(false), message.inspect
      end
    end
  end

  it "loads alone, without Steer" do
    lib = File.expand_path("../lib", __dir__)
    script = 'require "samagotchi/speaker"; abort "steer" if defined?(Samagotchi::Steer)'
    _out, err, status = Open3.capture3(RbConfig.ruby, "-w", "-I", lib, "-e", script)
    expect(status).to be_success, err
  end

  # Speaker reads of the messages Steer makes (Steer.merge, Steer.message)
  # and of saved lines; they were Steer's names until Steer stopped
  # forwarding them.
  it ".person? is a steer from the user or the parent agent" do
    expect(described_class.person?({ kind: "steer", source: "user" })).to be(true)
    expect(described_class.person?({ kind: "steer", source: "parent_agent" })).to be(true)
    expect(described_class.person?({ kind: "steer", source: "check-in" })).to be(false)
    expect(described_class.person?({ kind: "steer", source: "" })).to be(false)
  end

  it ".turn_prompt? is a prompt that started a turn: not a steer, not input merged into a running turn" do
    merged = Samagotchi::Steer.merge(["also this"]).messages.first
    expect(described_class.input?(merged)).to be(true)
    expect(described_class.prompt?(merged)).to be(true)
    expect(described_class.turn_prompt?(merged)).to be(false)
    expect(described_class.turn_prompt?({ role: "user", kind: "input" })).to be(false)
    expect(described_class.turn_prompt?({ role: "user", content: "x" })).to be(true)
    expect(described_class.turn_prompt?(Samagotchi::Steer.message(text: "x", source: "s"))).to be(false)
  end

  it ".turn_prompt? is also a context wake turn's note (system, turn_start), not any other note" do
    note = { role: "system", kind: "note", content: "[CONTEXT NOTE …]" }
    expect(described_class.turn_prompt?(note.merge(turn_start: true, turn_id: "t1"))).to be(true)
    expect(described_class.turn_prompt?({ role: "system", kind: "note", turn_start: true })).to be(true)
    expect(described_class.turn_prompt?(note)).to be(false)
    expect(described_class.turn_prompt?({ role: "system", content: "sys" })).to be(false)
  end

  it ".shell_line? is a stored `!cmd` record: no turn id" do
    expect(described_class.shell_line?({ role: "user", content: "!(ls)\nfile" })).to be(true)
    expect(described_class.shell_line?({ role: "user", content: "!(ls)\nfile", turn_id: "t1" })).to be(false)
    expect(described_class.shell_line?({ role: "user", content: "!(ls)", turn_id: "t1" })).to be(false)
    expect(described_class.shell_line?({ role: "user", content: "hello" })).to be(false)
    expect(described_class.shell_line?({ role: "user", content: [{ type: "text" }] })).to be(false)
    expect(described_class.shell_line?(nil)).to be(false)
  end

  it ".turn_opening? is a turn prompt that isn't a `!cmd` record: a wake note or report counts" do
    expect(described_class.turn_opening?({ role: "user", content: "hi" })).to be(true)
    expect(described_class.turn_opening?({ role: "user", content: "!(ls)\nfile" })).to be(false)
    expect(described_class.turn_opening?({ role: "user", content: "!(ls) typed in a prompt", turn_id: "t1" })).to be(true)
    expect(described_class.turn_opening?({ role: "system", kind: "note", turn_start: true, turn_id: "t1" })).to be(true)
    expect(described_class.turn_opening?({ role: "system", kind: "note" })).to be(false)
    expect(described_class.turn_opening?({ role: "user", kind: "input", turn_start: true, turn_id: "t1" })).to be(true)
    expect(described_class.turn_opening?({ role: "user", kind: "input" })).to be(false)
    expect(described_class.turn_opening?(Samagotchi::Steer.message(text: "x", source: "s"))).to be(false)
  end

  it ".opening_stamp is an opening's turn_id, else its opening_id; nil for neither (an older chi's line)" do
    expect(described_class.opening_stamp({ role: "user", content: "hi", turn_id: "t1", opening_id: "o1" })).to eq("t1")
    expect(described_class.opening_stamp({ role: "user", opening_id: "o1" })).to eq("o1")
    expect(described_class.opening_stamp({ role: "user", content: "hi", turn_id: "" })).to be_nil
  end

  it ".recovery? is KernelLoop's mid-turn line: a user line that opens no turn" do
    line = { role: "user", kind: Samagotchi::Speaker::RECOVERY_KIND, content: "Continue the previous assistant message" }
    expect(described_class.recovery?(line)).to be(true)
    expect(described_class.recovery?({ role: "user", content: "hi" })).to be(false)
    expect(described_class.turn_prompt?(line)).to be(false)
    expect(described_class.turn_opening?(line)).to be(false)
    expect(described_class.prompt?(line)).to be(true)
    expect(Samagotchi::Steer.header(line)).to be_nil
  end

  it ".prompt? is a user message that is not a steer" do
    expect(described_class.prompt?({ role: "user", content: "x" })).to be(true)
    expect(described_class.prompt?(Samagotchi::Steer.message(text: "x", source: "s"))).to be(false)
    expect(described_class.prompt?({ role: "user", kind: "steer" })).to be(false)
    expect(described_class.prompt?({ role: "model", content: "x" })).to be(false)
  end

  it ".author_for and .participant_id turn a participant id into its author and back" do
    expect(described_class.author_for("abc")).to eq("p:abc")
    expect(described_class.participant_id("p:abc")).to eq("abc")
    expect([described_class.participant_id("abc"), described_class.participant_id(nil)]).to eq(["abc", ""])
  end
end
