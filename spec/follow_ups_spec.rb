# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require "spec_helper"
require "samagotchi/follow_ups"

# What the owner wrote after an answer (runtime.follow_ups, docs/pages.md):
# made-up session files as plain JSON, inline and split, under a tmp
# XDG_STATE_HOME, read at a fixed now.
RSpec.describe Samagotchi::FollowUps do
  let(:now) { Time.utc(2026, 11, 30, 12) }
  let(:root) { "/work/proj" }

  around do |example|
    Dir.mktmpdir("follow-ups") do |tmp|
      with_env("XDG_STATE_HOME" => File.join(tmp, "state"), "TZ" => "UTC") { example.run }
    end
  end

  def sessions_dir = Samagotchi::Session.default_state_dir
  def iso(time) = time.utc.iso8601(3)
  def sid(n) = format("44444444-aaaa-4aaa-8aaa-%012d", n)

  def write(n, messages, root: self.root, updated: now - 60, created: now - 7200, split: false, cards: nil, **fields)
    id = sid(n)
    dir = File.join(sessions_dir, id)
    FileUtils.mkdir_p(dir)
    data = { "id" => id, "mode" => "assist", "model_name" => "main:m1", "working_directory" => root || "/nowhere",
             "created_at" => iso(created), "updated_at" => iso(updated), "project_root" => root }
    data = data.merge(fields.transform_keys(&:to_s)).compact
    if split
      lines = messages.map { |message| "#{JSON.generate(message)}\n" }.join
      File.write(File.join(dir, "messages-c0ffee02.jsonl"), lines)
      data["messages_log"] = { "v" => 1, "file" => "messages-c0ffee02.jsonl", "count" => messages.size, "bytes" => lines.bytesize }
    else
      data["messages"] = messages
    end
    File.write(File.join(sessions_dir, "#{id}.json"), JSON.generate(data))
    File.write(File.join(dir, "cards.json"), JSON.generate("version" => 2, "entries" => cards)) if cards
    id
  end

  def asked(content, turn_id, client_id: "web:tab1", at: now - 600, **fields)
    { "role" => "user", "content" => content, "turn_id" => turn_id, "client_id" => client_id, "at" => iso(at) }
      .merge(fields.transform_keys(&:to_s)).compact
  end

  def said(content, **fields) = { "role" => "model", "content" => content }.merge(fields.transform_keys(&:to_s))

  # An opening, its answer, then +message+.
  def exchange(message, answer: "the answer") = [asked("start", "t0"), said(answer), message]

  def read(**) = described_class.read(project: :all, now: now, **)
  def texts(result = read) = result.pairs.map { |pair| [pair.answer, pair.message] }

  it "pairs the turn's last answer with the owner's next message, not a step's text or a tool's output" do
    write(1, [asked("start", "t0"), said("let me look", tool_calls: [{ "id" => "c1", "name" => "read", "arguments" => {} }]),
              { "role" => "tool_response", "content" => "TOOL-OUTPUT", "tool_call_id" => "c1" },
              said("the answer"), asked("no, the scenario first", "t1")])
    result = read
    expect(result.pairs).to eq([described_class::Pair.new(session_id: sid(1), project: "/work/proj", at: iso(now - 600),
                                                          answer: "the answer", message: "no, the scenario first", via_send: false)])
    expect(result.to_h.slice(:picked_by, :days, :since, :sessions_capped, :unreadable))
      .to eq(picked_by: "all", days: 7, since: "2026-11-23T00:00:00Z", sessions_capped: false, unreadable: 0)
  end

  it "reads split and inline sessions alike, oldest message first" do
    write(1, exchange(asked("second", "t1", at: now - 60)), split: true)
    write(2, exchange(asked("first", "t2", at: now - 120)))
    expect(texts.map(&:last)).to eq(%w[first second])
  end

  describe "whose message" do
    it "takes a web tab's, a TUI's and chi send's, and marks chi send's" do
      %w[web:tab1 tui:123 cli:send spawn:first].each_with_index do |client, n|
        write(n, exchange(asked(client, "t-#{n}", client_id: client)))
      end
      expect(read.pairs.to_h { |pair| [pair.message, pair.via_send] })
        .to eq("web:tab1" => false, "tui:123" => false, "cli:send" => true, "spawn:first" => false)
    end

    {
      "a schedule's" => { client_id: "system:schedule:beat0001" },
      "a delegating parent's" => { client_id: "delegate:aaaaaaaa" },
      "an agent's" => { client_id: "agent:claude", source: "agent:claude" },
      "a driving agent's (no source)" => { client_id: "agent:claude" },
      "another session's" => { client_id: "session:aaaaaaaa", source: "session:aaaaaaaa" },
      "a plugin's" => { client_id: "plugin" },
      "a reminder's" => { client_id: "system:reminder" },
      "an unknown sender's" => { client_id: "robot:1" },
      "a participant's" => { client_id: "participant:p1", author: "p:p1" },
      "a participant's with no sender id" => { client_id: nil, author: "p:p1" },
      "an agent's with no sender id" => { client_id: nil, source: "agent:claude" },
      "the page's Restart" => { client_id: "web:restart" },
      "chi answer's" => { client_id: "cli:answer" },
      "a Verify button's" => { verify: { "turn_id" => "x", "quote" => "y" } }
    }.each do |whose, fields|
      it "leaves out #{whose}" do
        write(1, exchange(asked("NOT-MINE", "t1", **fields)))
        expect(read.pairs).to eq([])
      end
    end

    it "leaves out a steer, a merged line, a ! line, a recovery line and a delegate's report" do
      write(1, [asked("start", "t0"), said("the answer"),
                asked("steer", nil, kind: "steer", source: "user"), asked("merged", nil, kind: "input"),
                asked("!(ls)\nout", nil), asked("go on", nil, kind: "recovery"),
                asked("report", "t1", kind: "input", source: "delegate_report", turn_start: true, client_id: "child:aaaaaaaa")])
      expect(read.pairs).to eq([])
    end

    it "reads a message with no sender as the owner's only in a session a person started" do
      write(1, exchange(asked("mine", "t1", client_id: nil)))
      write(2, exchange(asked("scheduled", "t2", client_id: nil)), first_turn_client_id: "system:schedule:beat0001")
      write(3, exchange(asked("delegated", "t3", client_id: nil)), delegate: true)
      expect(texts.map(&:last)).to eq(["mine"])
    end

    it "pairs the owner's reply with a schedule's answer" do
      write(1, [asked("nightly", "t0", client_id: "system:schedule:beat0001"), said("the report"), asked("wrong file", "t1")],
            first_turn_client_id: "system:schedule:beat0001")
      expect(texts).to eq([["the report", "wrong file"]])
    end
  end

  describe "which answer" do
    it "never carries an older turn's answer over a turn that left none, and counts it" do
      write(1, [asked("start", "t0"), said("the answer"), asked("robot", "t1", client_id: "plugin"), asked("again", "t2")])
      result = read
      expect([result.pairs, result.left_out.unanswered]).to eq([[], 1])
    end

    it "takes no step's text for an answer when the turn stopped there" do
      write(1, [asked("start", "t0"), said("let me look", tool_calls: [{ "id" => "c1", "name" => "read", "arguments" => {} }]),
                asked("stop, wrong file", "t1")])
      result = read
      expect([result.pairs, result.left_out.unanswered]).to eq([[], 1])
    end

    it "goes over a ! line between the answer and the message" do
      write(1, [asked("start", "t0"), said("the answer"), asked("!(ls)\nout", nil), asked("next", "t1")])
      expect(texts).to eq([["the answer", "next"]])
    end

    it "takes the thoughts and call markup out of a raw answer" do
      write(1, exchange(asked("next", "t1"), answer: "SECRET-THOUGHT</think>shown"))
      expect(texts).to eq([%w[shown next]])
    end
  end

  describe "what is left out and counted" do
    it "counts a continued session's first message, and not a new session's" do
      write(1, [asked("go on from there", "t1"), said("a")], continues: sid(9))
      write(2, [asked("a new task", "t2"), said("b")])
      result = read
      expect([result.pairs, result.left_out.to_h]).to eq([[], { continued: 1, unanswered: 0, card_texts: 0, reflect_sessions: 0 }])
    end

    it "counts the texts the owner typed on a card, without the text" do
      card = lambda do |answer, at = (now - 60)|
        { "type" => "question", "pending_question" => { "id" => "q", "created_at" => iso(at) }, "answer" => answer }
      end
      write(1, [], cards: [card.call({ "freeform" => "CARD-TEXT" }), card.call({ "freeform" => "" }),
                           card.call({ "freeform" => "x", "by" => "parent_agent" }),
                           card.call({ "freeform" => "old" }, now - (20 * 86_400)), { "type" => "hook_notice" }])
      result = read
      expect(result.left_out.card_texts).to eq(1)
      expect(result.inspect).not_to include("CARD-TEXT")
    end

    it "skips a reflect session whole, by any opening that names a reflect skill" do
      write(1, [asked("Reflect: follow skill_reflect_corrections.", "t0"), said("1. …"), asked("apply 1", "t1")])
      write(2, [asked("Reflect: follow skill_reflect.", "t2", client_id: "system:schedule:r1"), said("1. …"), asked("reject 1", "t3")])
      result = read
      expect([result.pairs, result.left_out.reflect_sessions]).to eq([[], 2])
    end

    it "leaves out scratch and test sessions, a picture with no text, and what is older than the window's midnight" do
      write(1, exchange(asked("scratch", "t1")), scratch: true)
      write(2, exchange(asked("test", "t2")), test_run: true)
      write(3, exchange(asked("  ", "t3")))
      write(4, exchange(asked("old", "t4", at: Time.utc(2026, 11, 22, 23, 59))))
      write(5, exchange(asked("just in", "t5", at: Time.utc(2026, 11, 23))))
      expect(texts.map(&:last)).to eq(["just in"])
    end

    it "counts a turn once when a plugin's fork copied it, the older session's" do
      write(2, exchange(asked("once", "t1")), created: now - 60, parent_id: sid(1), first_turn_client_id: "plugin")
      write(1, exchange(asked("once", "t1")))
      expect(read.pairs.map(&:session_id)).to eq([sid(1)])
    end

    it "counts a session file that doesn't read, and reads the others" do
      write(1, exchange(asked("ok", "t1")))
      write(2, exchange(asked("gone", "t2")), split: true)
      File.delete(File.join(sessions_dir, sid(2), "messages-c0ffee02.jsonl"))
      result = read
      expect([texts(result).map(&:last), result.unreadable]).to eq([["ok"], 1])
    end
  end

  it "reads one project's sessions for a folder in it" do
    write(1, exchange(asked("here", "t1")))
    write(2, exchange(asked("there", "t2")), root: "/work/other")
    allow(Samagotchi::ProjectScope).to receive(:root_for).and_call_original
    allow(Samagotchi::ProjectScope).to receive(:root_for).with("/work/proj/lib", cache: anything).and_return("/work/proj")
    result = described_class.read(project: "/work/proj/lib", now: now)
    expect([texts(result).map(&:last), result.project.name, result.picked_by]).to eq([["here"], "proj", "folder"])
  end

  describe "the texts" do
    def pair_of(message: "next", answer: "the answer")
      write(1, exchange(asked(message, "t1"), answer: answer))
      read.pairs.first
    end

    it "keeps the answer's end, the message's start and each quote's start, and says what was cut" do
      pair = pair_of(answer: "#{"a" * 100}#{"z" * 650}", message: "> #{"q" * 200}\nmy words #{"m" * 600}END")
      expect(pair.answer).to eq("[… 100 characters cut]\n#{"z" * 650}")
      expect(pair.message).to start_with("> #{"q" * 118} [… 83 characters cut]\nmy words mmm")
      expect(pair.message).to match(/m\n\[… \d+ characters cut\]\z/)
      expect(pair.message).not_to include("END")
    end

    it "redacts a key before the cut, so half a key never shows, and the home as ~" do
      key = "sk-ant-#{"k" * 40}"
      pair = pair_of(answer: "#{key} #{"z" * 635}", message: "#{"m" * 440} #{key} in #{Dir.home}/x")
      expect(pair.answer).to include("[redacted]")
      expect("#{pair.answer}#{pair.message}").not_to include("kkkk")
      expect(pair_of(message: "see #{Dir.home}/x").message).to eq("see ~/x")
    end

    it "takes out terminal controls and direction marks, and finds a key they split" do
      pair = pair_of(answer: "a\e[31mb\u202Ec\rd\u2028e\n\n\nf", message: "sk-ant-\u200Ekkkkkkkk\ekkkkkkkkkkkkkkk")
      expect(pair.answer).to eq("a[31mbc\nd\ne\nf")
      expect(pair.message).to eq("[redacted]")
    end
  end
end
