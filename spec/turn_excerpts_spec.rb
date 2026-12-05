# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require "spec_helper"
require "samagotchi/turn_excerpts"

# The failing calls of given turns (runtime.turn_excerpts, docs/pages.md):
# fixture session files as plain JSON with native tool_calls and
# tool_response messages paired by tool_call_id, and analytics.json records
# as SessionMetrics writes them.
RSpec.describe Samagotchi::TurnExcerpts do
  let(:started) { "2026-11-30T10:00:00.000Z" }

  around do |example|
    Dir.mktmpdir("turn-excerpts") { |tmp| with_env("XDG_STATE_HOME" => File.join(tmp, "state")) { example.run } }
  end

  def sid(n) = format("22222222-aaaa-4aaa-8aaa-%012d", n)
  def sessions_dir = Samagotchi::SessionPaths.default_state_dir

  def write(n, messages:, turns:, tools:)
    FileUtils.mkdir_p(File.join(sessions_dir, sid(n)))
    File.write(File.join(sessions_dir, "#{sid(n)}.json"), JSON.generate("id" => sid(n), "messages" => messages))
    File.write(File.join(sessions_dir, sid(n), "analytics.json"),
               JSON.generate("turn_records" => turns, "tool_records" => tools))
    sid(n)
  end

  def turn(id, status: "completed", **fields) = { "id" => id, "status" => status, "started_at" => started }.merge(fields.transform_keys(&:to_s))

  def record(turn_id, tool, status, iteration, index, **fields)
    { "id" => "#{turn_id}:#{iteration}:#{index}", "turn_id" => turn_id, "iteration" => iteration, "call_index" => index,
      "tool" => tool, "status" => status }.merge(fields.transform_keys(&:to_s))
  end

  def call(id, name, arguments) = { "id" => id, "name" => name, "arguments" => arguments }
  def response(id, content) = { "role" => "tool_response", "content" => content, "tool_call_id" => id }

  # One turn of two iterations: read ok, then execute (error) and
  # call_tool (blocked); then an answer. The next turn follows.
  def standard_session(n = 1)
    write(
      n,
      messages: [
        { "role" => "user", "content" => "SECRET   PROMPT\n text", "turn_id" => "t1" },
        { "role" => "model", "content" => "", "thinking" => "SECRET-THINKING", "tool_calls" => [call("c1", "read", { "path" => "a.rb" })] },
        response("c1", "[read]\nSECRET-OK-OUTPUT"),
        { "role" => "model", "content" => "", "tool_calls" => [
          call("c2", "execute", { "command" => "rake   spec" }),
          call("c3", "call_tool", { "tool" => "github/search_issues", "arguments" => { "q" => "x" } })
        ] },
        response("c2", "[execute]\nexit: 1\nboom   at line 3"),
        response("c3", "[call_tool]\ndenied: not in this toolkit"),
        { "role" => "model", "content" => "SECRET-ANSWER done" },
        { "role" => "user", "content" => "next", "turn_id" => "t2" },
        { "role" => "model", "content" => "", "tool_calls" => [call("c9", "execute", { "command" => "other turn" })] },
        response("c9", "[execute]\nOTHER-TURN-OUTPUT")
      ],
      turns: [turn("t1"), turn("t2")],
      tools: [record("t1", "read", "ok", 1, 1), record("t1", "execute", "error", 2, 1),
              record("t1", "call_tool", "blocked", 2, 2), record("t2", "execute", "error", 1, 1)]
    )
  end

  describe "pairing" do
    let(:opening) { { "role" => "user", "content" => "p", "turn_id" => "t" } }

    it "pairs an error and a blocked record with their call's arguments and result, and a call_tool's target" do
      id = standard_session
      result = described_class.read([[id, "t1"]])
      excerpt = result.excerpts.first
      expect(excerpt.to_h.slice(:session_id, :turn_id, :started_at, :status, :failure, :paired, :prompt, :answer))
        .to eq(session_id: id, turn_id: "t1", started_at: started, status: "completed", failure: nil, paired: true,
               prompt: nil, answer: nil)
      expect(excerpt.calls).to eq([
        described_class::Call.new(tool: "execute", target: nil, status: "error",
                                  args: '{"command":"rake spec"}', result: "[execute] exit: 1 boom at line 3"),
        described_class::Call.new(tool: "call_tool", target: "github/search_issues", status: "blocked",
                                  args: '{"tool":"github/search_issues","arguments":{"q":"x"}}',
                                  result: "[call_tool] denied: not in this toolkit")
      ])
      expect(result.to_h.slice(:left_out, :unpaired, :unreadable)).to eq(left_out: 0, unpaired: 0, unreadable: 0)
    end

    it "takes a call_tool's target from its name argument, and pairs a record named by the MCP tool" do
      id = write(1, messages: [{ "role" => "user", "content" => "p", "turn_id" => "t" },
                               { "role" => "assistant", "tool_calls" => [
                                 { "id" => "c1", "function" => { "name" => "call_tool", "arguments" => '{"name":"chi/list_sessions"}' } },
                                 call("c2", "call_tool", { "name" => "chi/send_note" })
                               ] },
                               response("c1", "bad"), response("c2", "worse")],
                 turns: [turn("t")],
                 tools: [record("t", "chi/list_sessions", "error", 1, 1), record("t", "send_note", "error", 1, 2, via: "call_tool")])
      calls = described_class.read([[id, "t"]]).excerpts.first.calls
      expect(calls.map { |c| [c.tool, c.target, c.args, c.result] })
        .to eq([["chi/list_sessions", "chi/list_sessions", '{"name":"chi/list_sessions"}', "bad"],
                ["send_note", "chi/send_note", '{"name":"chi/send_note"}', "worse"]])
    end

    def unpaired(messages, tools)
      id = write(1, messages: messages, turns: [turn("t")], tools: tools)
      described_class.read([[id, "t"]])
    end

    it "leaves a turn unpaired, with no arguments or result, when a record has no call at its place" do
      result = unpaired([opening, { "role" => "model", "tool_calls" => [call("c1", "execute", {})] }, response("c1", "x")],
                        [record("t", "execute", "error", 1, 2)])
      expect(result.unpaired).to eq(1)
      expect(result.excerpts.first.to_h.slice(:paired, :calls))
        .to eq(paired: false, calls: [described_class::Call.new(tool: "execute", target: nil, status: "error", args: nil, result: nil)])
    end

    it "leaves a turn unpaired on a name mismatch, a joined raw-prompt response and a shifted numbering" do
      mismatch = unpaired([opening, { "role" => "model", "tool_calls" => [call("c1", "read", {})] }, response("c1", "x")],
                          [record("t", "execute", "error", 1, 1)])
      joined = unpaired([opening, { "role" => "tool_response", "content" => "[execute]\nx\n\n---\n\n[read]\ny" }],
                        [record("t", "execute", "error", 1, 1), record("t", "read", "ok", 1, 2)])
      # A generation that left no tool-call message (a cut retry) shifts the
      # record's iteration: the names agree, the places don't.
      shifted = unpaired([opening, { "role" => "model", "tool_calls" => [call("c1", "execute", {})] }, response("c1", "x"),
                          { "role" => "model", "tool_calls" => [call("c2", "execute", {})] }, response("c2", "y")],
                         [record("t", "execute", "ok", 1, 1), record("t", "execute", "error", 3, 1)])
      [mismatch, joined, shifted].each do |result|
        expect([result.unpaired, result.excerpts.first.paired, result.excerpts.first.calls.map(&:args)]).to eq([1, false, [nil]])
      end
    end

    it "leaves a turn unpaired when every record finds a call by place but the whole sequence differs" do
      # Three iterations of execute, records for two: each record's (iteration,
      # position) has a same-named call, but the sequences don't match.
      calls = Array.new(3) { |i| [{ "role" => "model", "tool_calls" => [call("c#{i}", "execute", {})] }, response("c#{i}", "r#{i}")] }
      result = unpaired([opening, *calls.flatten], [record("t", "execute", "ok", 1, 1), record("t", "execute", "error", 2, 1)])
      expect([result.unpaired, result.excerpts.first.calls.map(&:result)]).to eq([1, [nil]])
    end

    it "leaves a continue turn (no message carries its id) unpaired" do
      id = standard_session
      File.write(File.join(sessions_dir, id, "analytics.json"),
                 JSON.generate("turn_records" => [turn("t3", continue: true)],
                               "tool_records" => [record("t3", "execute", "error", 1, 1)]))
      result = described_class.read([[id, "t3"]])
      expect([result.unpaired, result.excerpts.first.calls.map(&:tool)]).to eq([1, ["execute"]])
    end
  end

  describe "cuts and caps" do
    it "cuts arguments at 200 and results at 300 with …, collapses whitespace, and cuts Cyrillic on a character" do
      id = write(1, messages: [opening_for("t"), { "role" => "model", "tool_calls" => [call("c1", "execute", "a  \n" * 150)] },
                               response("c1", "я" * 400)],
                 turns: [turn("t")], tools: [record("t", "execute", "error", 1, 1)])
      call = described_class.read([[id, "t"]]).excerpts.first.calls.first
      expect(call.args.length).to eq(200)
      expect(call.args).to end_with("a a…")
      expect(call.result).to eq("#{"я" * 299}…")
      expect(call.result).to be_valid_encoding
    end

    def opening_for(turn_id) = { "role" => "user", "content" => "p", "turn_id" => turn_id }

    it "keeps at most 8 calls a turn" do
      calls = Array.new(10) { |i| call("c#{i}", "execute", {}) }
      id = write(1, messages: [opening_for("t"), { "role" => "model", "tool_calls" => calls },
                               *calls.map { |c| response(c["id"], "e") }],
                 turns: [turn("t")], tools: Array.new(10) { |i| record("t", "execute", "error", 1, i + 1) })
      expect(described_class.read([[id, "t"]]).excerpts.first.calls.size).to eq(8)
    end

    it "spends the budget in the order given: later calls are left out, a later failure line still fits" do
      id = write(1, messages: [opening_for("a"), { "role" => "model", "tool_calls" => [call("c1", "execute", {}), call("c2", "execute", {})] },
                               response("c1", "x" * 300), response("c2", "y" * 300),
                               opening_for("b"), { "role" => "model", "tool_calls" => [call("c3", "execute", {})] },
                               response("c3", "z" * 300)],
                 turns: [turn("a"), turn("b", status: "failed", failure: { "summary" => "host main rejected: HTTP 404" })],
                 tools: [record("a", "execute", "error", 1, 1), record("a", "execute", "error", 1, 2),
                         record("b", "execute", "error", 1, 1)])
      result = described_class.read([[id, "a"], [id, "b"]], max_chars: 400)
      a, b = result.excerpts
      expect([a.turn_id, a.calls.map(&:result).map { _1[0] }]).to eq(["a", ["x"]])
      expect([b.turn_id, b.failure, b.calls]).to eq(["b", "host main rejected: HTTP 404", []])
      expect(result.left_out).to eq(2)
    end

    it "gives a failed turn's failure line (summary, else message), cut at 300" do
      id = write(1, messages: [opening_for("a"), opening_for("b")],
                 turns: [turn("a", status: "failed", failure: { "summary" => "s #{"w" * 400}" }),
                         turn("b", status: "failed", failure: { "message" => "connection refused", "error_class" => "E" })],
                 tools: [])
      a, b = described_class.read([[id, "a"], [id, "b"]]).excerpts
      expect([a.failure.length, a.failure[-1], b.failure]).to eq([300, "…", "connection refused"])
      expect([a.paired, a.calls]).to eq([true, []])
    end

    it "redacts key shapes and the home in every field before cutting" do
      key = "sk-ant-#{"a" * 30}"
      id = write(1, messages: [{ "role" => "user", "content" => "use #{key}", "turn_id" => "t" },
                               { "role" => "model", "tool_calls" => [call("c1", "execute", { "command" => "curl -H 'Authorization: Bearer abc123'" })] },
                               response("c1", "#{Dir.home}/x failed with #{key}"),
                               { "role" => "model", "content" => "token=hunter2 done" }],
                 turns: [turn("t", status: "failed", failure: { "summary" => "bad key #{key}" })],
                 tools: [record("t", "execute", "error", 1, 1)])
      excerpt = described_class.read([[id, "t"]], include_text: true).excerpts.first
      call = excerpt.calls.first
      expect(call.result).to eq("~/x failed with [redacted]")
      expect(call.args).to include("[redacted]")
      expect(call.args).not_to include("abc123")
      expect([excerpt.failure, excerpt.prompt, excerpt.answer]).to eq(["bad key [redacted]", "use [redacted]", "token=[redacted] done"])
    end

    it "redacts and cuts a call_tool's target and the record's tool like the other fields" do
      long = "#{Dir.home}/srv/#{"x" * 300}"
      id = write(1, messages: [opening_for("t"), { "role" => "model", "tool_calls" => [call("c1", "call_tool", { "tool" => long })] },
                               response("c1", "bad")],
                 turns: [turn("t")], tools: [record("t", long, "error", 1, 1)])
      call = described_class.read([[id, "t"]]).excerpts.first.calls.first
      [call.target, call.tool].each do |text|
        expect(text).to start_with("~/srv/x")
        expect(text).not_to include(Dir.home)
        expect(text.length).to eq(200)
        expect(text).to end_with("…")
      end
    end
  end

  describe "text" do
    def all_strings(value)
      case value
      when String then [value]
      when Data then value.to_h.values.flat_map { all_strings(_1) }
      when Array then value.flat_map { all_strings(_1) }
      else []
      end
    end

    it "holds no prompt, answer, thinking, successful output or other turn's text without include_text" do
      id = standard_session
      text = all_strings(described_class.read([[id, "t1"]])).join("\n")
      %w[SECRET SECRET-THINKING SECRET-OK-OUTPUT SECRET-ANSWER OTHER-TURN].each { |word| expect(text).not_to include(word) }
    end

    it "adds the turn's opening user message and last assistant text, cut, with include_text" do
      id = standard_session
      excerpt = described_class.read([[id, "t1"]], include_text: true).excerpts.first
      expect([excerpt.prompt, excerpt.answer]).to eq(["SECRET PROMPT text", "SECRET-ANSWER done"])
    end

    it "holds no prompt, answer or calls for a participant's turn" do
      id = standard_session
      path = File.join(sessions_dir, "#{id}.json")
      data = JSON.parse(File.read(path))
      data["messages"].first.merge!("author" => "p:p_1", "author_name" => "Ann")
      File.write(path, JSON.generate(data))
      excerpt = described_class.read([[id, "t1"]], include_text: true).excerpts.first
      expect([excerpt.prompt, excerpt.answer]).to eq([nil, nil])
      expect([excerpt.calls, excerpt.paired, excerpt.failure]).to eq([[], true, nil])
    end
  end

  describe "errors" do
    it "counts a session file that doesn't parse as unreadable and leaves its turns out; an unknown id silently" do
      id = standard_session
      File.write(File.join(sessions_dir, "#{sid(2)}.json"), "{broken")
      FileUtils.mkdir_p(File.join(sessions_dir, sid(2)))
      result = described_class.read([[sid(2), "t1"], [sid(3), "t1"], %w[not-an-id t1], [id, "nope"], [id, "t1"]])
      expect([result.excerpts.map(&:turn_id), result.unreadable]).to eq([["t1"], 1])
    end

    it "counts a session whose messages can't be read (SessionMessages::Corrupt) as unreadable" do
      id = standard_session
      allow(Samagotchi::SessionMessages).to receive(:of_file).and_raise(Samagotchi::SessionMessages::Corrupt, "short log")
      result = described_class.read([[id, "t1"]])
      expect([result.excerpts, result.unreadable]).to eq([[], 1])
    end

    it "skips a pair without a String turn id, even when a turn record has no id" do
      id = write(1, messages: [{ "role" => "user", "content" => "p" }],
                 turns: [{ "status" => "failed", "started_at" => started }], tools: [])
      result = described_class.read([[id], [id, nil], nil, [id, 7]])
      expect([result.excerpts, result.unpaired]).to eq([[], 0])
    end

    it "parses a session asked for two turns once" do
      id = standard_session
      allow(File).to receive(:read).and_call_original
      described_class.read([[id, "t1"], [id, "t2"]])
      expect(File).to have_received(:read).with(Samagotchi::SessionPaths.session_file(id)).once
    end
  end

  it "pins each value's members" do
    expect(described_class::Result.members).to eq(%i[excerpts left_out unpaired unreadable])
    expect(described_class::Excerpt.members).to eq(%i[session_id turn_id started_at status failure calls paired prompt answer])
    expect(described_class::Call.members).to eq(%i[tool target status args result])
  end
end
