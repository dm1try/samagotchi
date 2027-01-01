# frozen_string_literal: true

require "json"
require "samagotchi/client_id"

RSpec.describe Samagotchi::ClientId do
  # Every id chi makes, as a producer writes it: whether it is a human's input.
  let(:known) do
    {
      nil => true,
      "spawn:first" => true,
      "card:answer" => true,
      "web:ab12cd34" => true,
      "web:restart" => true,
      "tui:4242" => true,
      "cli:send" => true,
      "cli:answer" => false,
      "cli:restart" => false,
      "delegate:1234abcd" => false,
      "child:1234abcd" => false,
      "context:pr-123" => false,
      "task:3f9a2c1d" => false,
      "switch:probe" => false,
      "system:reminder" => false,
      "plugin" => false,
      "relay:1234abcd" => false,
      "participant:p_0123abcd" => true,
      "agent:claude" => false,
      "session:ab12cd34" => false,
      "forward:ab12cd34" => false
    }
  end

  it "keeps the ids older and newer chis send each other" do
    expect([described_class::WEB_PREFIX, described_class::WEB_RESTART, described_class::TUI_PREFIX,
            described_class::CLI_SEND, described_class::CLI_ANSWER, described_class::CLI_RESTART,
            described_class::DELEGATE_PREFIX, described_class::CHILD_PREFIX, described_class::CONTEXT_PREFIX,
            described_class::TASK_PREFIX, described_class::SYSTEM_PREFIX, described_class::REMINDER, described_class::PLUGIN,
            described_class::RELAY_PREFIX, described_class::PARTICIPANT_PREFIX])
      .to eq(%w[web: web:restart tui: cli:send cli:answer cli:restart delegate: child: context: task: system:
                system:reminder plugin relay: participant:])
  end

  describe "the sender rows" do
    it "has a row for every id ClientId names, and every row is one of them" do
      constants = described_class.constants.map { |name| described_class.const_get(name) }.grep(String)
      expect(described_class::ROWS.map(&:match)).to match_array(constants)
    end

    it "finds the whole id first, then the longest prefix; NONE for nil, UNKNOWN for anything else" do
      expect(described_class.sender("system:reminder").origin).to eq("reminder")
      expect(described_class.sender("system:schedule:s1").wake).to eq(:schedule)
      expect(described_class.sender("system:other").wake).to eq(:automatic)
      expect(described_class.sender(nil)).to equal(described_class::NONE)
      expect(["", "webby", "plugin:x", "spawn:other"].map { |id| described_class.sender(id) }).to all(equal(described_class::UNKNOWN))
    end

    it "takes no sender as a human's, never the owner's" do
      expect([described_class.human?(nil), described_class.owner?(nil)]).to eq([true, false])
    end

    it "takes a worker's own first prompt and a person's card answer as the owner's, not interactive" do
      [described_class::FIRST_PROMPT, described_class::CARD_ANSWER].each do |id|
        expect([described_class.human?(id), described_class.owner?(id), described_class.interactive?(id)]).to eq([true, true, false])
      end
    end

    it "names a client case in the shared labels matrix for every row" do
      matrix = JSON.parse(File.read(File.expand_path("shared/labels_matrix.json", __dir__)))
      ids = matrix.dig("client_labels", "cases").map { |entry| entry["client_id"] }.compact
      described_class::ROWS.each do |row|
        expect(ids.any? { |id| row.prefix? ? id.start_with?(row.match) : id == row.match }).to be(true), row.match
      end
    end
  end

  # Whether chi web draws each sender's opening closed: one entry per row, so
  # a new sender must choose (docs/internals/web-frontend.md, How each kind
  # starts). Open: what the owner typed in a chi screen (and a participant).
  describe ".closed?" do
    let(:closed) do
      {
        "web:" => false, "web:restart" => false, "web:create" => false, "web:unnamed" => false, "tui:" => false,
        "spawn:first" => false, "card:answer" => false, "participant:" => false,
        "cli:send" => true, "cli:answer" => true, "cli:restart" => true, "delegate:" => true, "child:" => true,
        "context:" => true, "peer:" => true, "task:" => true, "switch:" => true, "system:" => true, "system:reminder" => true,
        "system:schedule:" => true, "plugin" => true, "relay:" => true, "agent:" => true, "session:" => true, "forward:" => false
      }
    end

    it "says it for every row: an opening's sender, by its client id" do
      expect(closed.keys).to match_array(described_class::ROWS.map(&:match))
      closed.each do |match, want|
        id = match.end_with?(":") ? "#{match}x1" : match
        expect(described_class.closed?(id)).to be(want), id
      end
    end

    it "is what no human typed, and chi send's (the desktop helper's, a script's); a forward's words are the owner's" do
      described_class::ROWS.reject { |row| [described_class::CLI_SEND, described_class::FORWARD_PREFIX].include?(row.match) }.each do |row|
        expect(row.closed).to be(!row.human), row.match
      end
      expect(described_class.human?("cli:send")).to be(true)
    end

    it "leaves no client id open, closes an id it doesn't know" do
      expect(described_class.closed?(nil)).to be(false)
      expect(["", "webby"].map { |id| described_class.closed?(id) }).to all(be(true))
    end
  end

  describe ".interactive?" do
    it "is a web tab or a chi TUI only: they see a command's reply and can answer it" do
      expect(%w[web:tab1 web:restart tui:4242].map { |id| described_class.interactive?(id) }).to all(be(true))
      expect([nil, "cli:send", "delegate:1234abcd", "plugin", "system:reminder", "child:1", "webby"]
               .map { |id| described_class.interactive?(id) }).to all(be(false))
    end
  end

  describe ".human?" do
    it "counts a human's input only: web, tui, chi send and no client id" do
      expect(known.keys.to_h { |id| [id, described_class.human?(id)] }).to eq(known)
    end

    it "does not count an id it doesn't know" do
      expect(%w[other other:1 cli:other webby tui plugin:x].map { |id| described_class.human?(id) }).to all(be(false))
    end
  end

  describe ".owner?" do
    it "counts the owner's web, TUI and chi send inputs, but not participants or automatic senders" do
      expect(%w[web:tab tui:4242 cli:send].map { |id| described_class.owner?(id) }).to all(be(true))
      expect(["participant:p_0123abcd", "delegate:1234abcd", "task:t1", "plugin"]
               .map { |id| described_class.owner?(id) }).to all(be(false))
    end
  end

  describe ".forward (the owner's words another session's model passed on)" do
    it "names the session by its first 8 characters, and is never the owner's: no right, no command" do
      id = described_class.forward("ab12cd34-0000-4000-8000-000000000000")
      expect(id).to eq("forward:ab12cd34")
      expect([described_class.forward?(id), described_class.forward?("session:ab12cd34"), described_class.forward?(nil)])
        .to eq([true, false, false])
      expect([described_class.human?(id), described_class.owner?(id), described_class.interactive?(id), described_class.typed?(id),
              described_class.agent?(id), described_class.session?(id)]).to all(be(false))
      expect(described_class.wake_kind(id)).to eq(:agent)
    end

    it "reads its name cleaned, ? when nothing is left, nil for another id" do
      expect(described_class.forward_name("forward:ab]\n[12cd34ef99")).to eq("ab12cd34")
      expect(described_class.forward_name("forward:")).to eq("?")
      expect(described_class.forward_name("session:ab12cd34")).to be_nil
      expect(described_class.session_name("forward:ab12cd34")).to be_nil
    end
  end

  describe ".button?" do
    it "is the page's Restart and a suffixed tab id: the owner pressed it, the page wrote the words" do
      expect(%w[web:restart web:ab12cd34:objectives].map { |id| described_class.button?(id) }).to all(be(true))
      expect([nil, "web:ab12cd34", "web:create", "web:unnamed", "tui:42", "cli:send", "system:schedule:s1"]
               .map { |id| described_class.button?(id) }).to all(be(false))
    end
  end

  describe ".switch (plan D: the worker's line for the agent's plugin switch)" do
    it "is no human's, never the owner's, never interactive: a sender naming itself so gets nothing a person has" do
      id = described_class.switch("probe")
      expect(id).to eq("switch:probe")
      expect([described_class.human?(id), described_class.owner?(id), described_class.interactive?(id)]).to eq([false, false, false])
      expect(described_class.wake_kind(id)).to eq(:automatic)
    end
  end

  describe ".delegate" do
    it "makes a delegating parent's id from its first 8 characters" do
      expect(described_class.delegate("0123abcd-ffff")).to eq("delegate:0123abcd")
      expect(described_class.delegate("0123abcd-ffff", unattended: true)).to eq("delegate:0123abcd:unattended")
      expect(described_class.origin(described_class.delegate("0123abcd-ffff"))).to eq("delegate")
    end
  end

  describe ".participant" do
    it "makes and tells a participant's id; a participant's is no interactive owner's" do
      expect(described_class.participant("p_0123abcd")).to eq("participant:p_0123abcd")
      expect(described_class.participant?("participant:p_0123abcd")).to be(true)
      expect([nil, "web:x", "participants", "reviewer", "cli:send", "p:p_0123abcd"].map { |id| described_class.participant?(id) })
        .to all(be(false))
      expect(described_class.interactive?("participant:p_0123abcd")).to be(false)
    end

    it "reads an unknown review:<id> as automatic input, not a participant's or the owner's" do
      expect([described_class.sender("review:p_0123abcd"), described_class.participant?("review:p_1"),
              described_class.owner?("review:p_1"), described_class.human?("review:p_1")])
        .to eq([described_class::UNKNOWN, false, false, false])
    end
  end

  describe ".origin" do
    it "names the turns chi runs on its own by their sender, and every other sender client" do
      origins = { "delegate:ab12cd34" => "delegate", "child:ab12cd34" => "delegate_report", "context:gh" => "context",
                  "task:t1" => "task", "switch:probe" => "switch", "system:reminder" => "reminder", "system:other" => "client", "web:x" => "client",
                  "cli:send" => "client", "plugin" => "client", nil => "client", "participant:p_0123abcd" => "participant" }
      expect(origins.keys.to_h { |id| [id, described_class.origin(id)] }).to eq(origins)
    end
  end

  describe ".wake_kind" do
    it "gives a person's ids the send row by allowlist, the unattended senders theirs, anything else the safe one" do
      kinds = { "cli:send" => :send, "web:x" => :send, described_class::WEB_UNNAMED => :send, "tui:1" => :send,
                described_class.schedule("s1") => :schedule, described_class::PLUGIN => :plugin,
                described_class.delegate("0123abcd") => :delegate, described_class.participant("p_1") => :participant,
                nil => :automatic, "" => :automatic, "webby" => :automatic, "system:reminder" => :automatic,
                "relay:ab12cd34" => :automatic }
      expect(kinds.keys.to_h { |id| [id, described_class.wake_kind(id)] }).to eq(kinds)
    end
  end
end
