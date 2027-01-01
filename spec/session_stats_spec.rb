# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "spec_helper"
require "samagotchi/session_metrics"
require "samagotchi/session_stats"

# The counts reader behind runtime.sessions (docs/pages.md): fixture session
# files, analytics.json and cards.json written as plain JSON with the
# writers' field names (SessionMetrics#end_turn, #finish_tool_record,
# Bridge::CardStore), under a tmp XDG_STATE_HOME, read at a fixed now.
RSpec.describe Samagotchi::SessionStats do
  let(:now) { Time.utc(2026, 11, 30, 12) }
  let(:since) { now - (14 * 86_400) }
  let(:root) { "/work/proj" }
  let(:secret_words) { %w[SECRET-PROMPT SECRET-TITLE SECRET-COMMAND SECRET-RESULT SECRET-FAILURE SECRET-SUMMARY] }

  around do |example|
    Dir.mktmpdir("session-stats") do |tmp|
      @tmp = tmp
      with_env("XDG_STATE_HOME" => File.join(tmp, "state")) { example.run }
    end
  end

  def sessions_dir = Samagotchi::Session.default_state_dir
  def iso(time) = time.utc.iso8601(3)
  def sid(n) = format("11111111-aaaa-4aaa-8aaa-%012d", n)

  # A session file (Session.list reads it) and its sidecars.
  def write_session(n, root: self.root, updated: now - 3600, created: now - 7200, messages: [], analytics: nil,
                    cards: nil, **fields)
    id = sid(n)
    FileUtils.mkdir_p(sessions_dir)
    data = { "id" => id, "mode" => "assist", "model_name" => "main:m1", "working_directory" => root || "/nowhere",
             "created_at" => iso(created), "updated_at" => iso(updated), "title" => "SECRET-TITLE",
             "last_prompt" => "SECRET-PROMPT", "messages" => messages, "project_root" => root }.merge(fields)
    File.write(File.join(sessions_dir, "#{id}.json"), JSON.generate(data.compact))
    dir = File.join(sessions_dir, id)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "analytics.json"), analytics.is_a?(String) ? analytics : JSON.generate(analytics)) if analytics
    File.write(File.join(dir, "cards.json"), cards.is_a?(String) ? cards : JSON.generate(cards)) if cards
    id
  end

  def turn(id, started, status: "completed", **fields)
    { "id" => id, "status" => status, "started_at" => iso(started), "completed_at" => iso(started + 5),
      "continue" => false, "resumed" => false, "model" => "m1", "model_ref" => "main:m1" }.merge(fields.transform_keys(&:to_s))
  end

  def tool(turn_id, tool, status = "ok", iteration: 1, call_index: 1, **fields)
    { "id" => "#{turn_id}:#{iteration}:#{call_index}", "turn_id" => turn_id, "iteration" => iteration,
      "call_index" => call_index, "tool" => tool, "status" => status }.merge(fields.transform_keys(&:to_s))
  end

  def question(turn_id, rule:, scopes: %w[once session], answer: nil, created: now - 60, **fields)
    entry = { "type" => "question", "in_turn" => true, "turn_id" => turn_id,
              "pending_question" => { "id" => "q-#{rand(1_000_000)}", "question" => "SECRET-COMMAND", "kind" => "approval",
                                      "created_at" => iso(created),
                                      "approval" => { "tool" => "execute", "command" => "SECRET-COMMAND", "rule" => rule,
                                                      "scopes" => scopes } } }
    entry["answer"] = answer if answer
    entry.merge(fields.transform_keys(&:to_s)).compact
  end

  def cards(*entries, version: 2) = { "version" => version, "turn_log" => [], "entries" => entries }

  def read(**) = described_class.read(now: now, **)
  def one(**) = read(**).sessions.first

  describe "the window" do
    it "keeps turns, their tool records and cards by started_at, messages by their time, and drops what has neither" do
      inside = now - (13 * 86_400)
      outside = since - 60
      write_session(
        1,
        messages: [
          { "role" => "user", "kind" => "input", "content" => "SECRET-PROMPT", "at" => iso(inside) },
          { "role" => "user", "kind" => "input", "content" => "x", "at" => iso(outside) },
          { "role" => "user", "kind" => "input", "content" => "no time" },
          { "role" => "user", "kind" => "steer", "source" => "skills", "content" => "x", "at" => iso(inside) },
          { "role" => "user", "kind" => "steer", "source" => "skills", "content" => "x", "at" => iso(outside) }
        ],
        analytics: { "turn_records" => [turn("t-in", inside), turn("t-out", outside)],
                     "tool_records" => [tool("t-in", "read", "error"), tool("t-out", "read", "error")] },
        cards: cards(
          question("t-in", rule: "r1", answer: { "selected_indices" => [0] }),
          question("t-out", rule: "r1", answer: { "selected_indices" => [0] }),
          question(nil, rule: "r2", created: inside),
          question(nil, rule: "r3", created: outside),
          { "type" => "hook_notice", "hook" => "a.rb (bundle skills)", "turn_id" => "t-in", "text" => "x" },
          { "type" => "hook_notice", "hook" => "a.rb (bundle skills)", "text" => "no turn id" }
        )
      )
      counts = one
      expect(counts.turns.map(&:id)).to eq(["t-in"])
      expect(counts.tool_errors_by_tool).to eq("read" => 1)
      expect([counts.mid_turn_lines, counts.steers_by_source]).to eq([1, { "skills" => 1 }])
      expect(counts.approvals_by_rule.keys).to contain_exactly("r1", "r2")
      expect(counts.approvals_by_rule["r1"]["asked"]).to eq(1)
      expect(counts.hook_notices_by_bundle).to eq("skills" => 1)
      expect(read.since).to eq(since.iso8601)
    end

    it "caps the days by session.retention_days" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("session.retention_days").and_return(7)
      write_session(1, analytics: { "turn_records" => [turn("a", now - (8 * 86_400)), turn("b", now - (6 * 86_400))] })
      listing = read
      expect(listing.since).to eq((now - (7 * 86_400)).iso8601)
      expect(listing.sessions.first.turns.map(&:id)).to eq(["b"])
    end

    it "reads the days asked for, 1 to 366, and says how many" do
      write_session(1, analytics: { "turn_records" => [turn("a", now - (80 * 86_400)), turn("b", now - (6 * 86_400))] })
      write_session(2, updated: now - (60 * 86_400), analytics: { "turn_records" => [turn("c", now - (60 * 86_400))] })
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("session.retention_days").and_return(0)
      seen = lambda do |**options|
        listing = read(**options)
        [listing.days, listing.since, listing.sessions.flat_map { |s| s.turns.map(&:id) }]
      end
      expect(seen.call).to eq([14, since.iso8601, ["b"]])
      expect(seen.call(days: 1)).to eq([1, (now - 86_400).iso8601, []])
      expect(seen.call(days: 366)).to eq([366, (now - (366 * 86_400)).iso8601, %w[a b c]])

      # The retention caps what was asked: there is nothing older to read.
      allow(Samagotchi::Config).to receive(:get).with("session.retention_days").and_return(70)
      expect(seen.call(days: 90)).to eq([70, (now - (70 * 86_400)).iso8601, %w[b c]])
    end

    it "refuses any other days with one plain message" do
      [0, -1, 367, 7.5, "30", nil].each do |days|
        expect { read(days: days) }
          .to raise_error(ArgumentError, "days: takes a whole number from 1 to 366, not #{days.inspect}")
      end
    end

    it "keeps a session updated in the window though created before it, and leaves out one updated before it" do
      write_session(1, created: since - 86_400)
      write_session(2, updated: since - 60, created: since - 120)
      expect(read.sessions.map(&:id)).to eq([sid(1)])
    end
  end

  describe "turns" do
    it "buckets the cancels, counts worker_stopped as interrupted and splits automatic turns" do
      t = now - 600
      records = [
        turn("c", t), turn("f", t, status: "failed", failure: { "summary" => "x" }),
        turn("u", t, status: "canceled", cancellation_reason: "user"),
        turn("k", t, status: "canceled", cancellation_reason: "ctrl_c"),
        turn("h1", t, status: "canceled", cancellation_reason: "hook", cancelled_by: "loop-guard"),
        turn("h2", t, status: "canceled", cancellation_reason: "hook"),
        turn("s", t, status: "canceled", cancellation_reason: "session_stopped"),
        turn("m", t, status: "canceled", cancellation_reason: "manual"),
        turn("n", t, status: "canceled"),
        # SessionMetrics#running_turn_record: a running turn's checkpoint.
        turn("w", t, status: "canceled", cancellation_reason: "worker_stopped"),
        turn("a", t, automatic: true)
      ].map { |r| r.transform_keys(&:to_s) }
      write_session(1, analytics: { "turn_records" => records })
      turns = one.turns.to_h { |tc| [tc.id, tc] }
      expect(turns.transform_values(&:cancel)).to eq(
        "c" => nil, "f" => nil, "u" => "you", "k" => "you", "h1" => "hook", "h2" => "hook", "s" => "other",
        "m" => "other", "n" => "other", "w" => "interrupted", "a" => nil
      )
      expect(turns.transform_values(&:cancel_bundle).compact).to eq("h1" => "loop-guard", "h2" => "hook")
      expect(turns.values.select(&:automatic).map(&:id)).to eq(["a"])
    end

    it "takes reported plus estimated cost from string keys (not 0)" do
      write_session(1, analytics: { "turn_records" => [turn("a", now - 60, cost: 0.25, cost_estimate: 0.5)] })
      expect(one.turns.first.cost).to eq(0.75)
    end

    it "falls back to model_ref without a configured host's prefix, and keeps a ref whose colon is no host" do
      # config.yml's hosts, without touching the suite's shared config file.
      allow(Samagotchi::ConfigFile).to receive(:section).and_call_original
      allow(Samagotchi::ConfigFile).to receive(:section).with("hosts").and_return("main" => { "url" => "http://127.0.0.1:8000" })
      write_session(1, analytics: { "turn_records" => [
        turn("a", now - 60, status: "failed", model: nil, model_ref: "main:org/m2-GGUF:Q4_K_M"),
        turn("b", now - 60, status: "failed", model: nil, model_ref: "org/m3-GGUF:UD-Q4_K_M"),
        turn("c", now - 60, model: "served-m", model_ref: "main:m1")
      ] })
      expect(one.turns.map(&:model)).to eq(["org/m2-GGUF:Q4_K_M", "org/m3-GGUF:UD-Q4_K_M", "served-m"])
    end

    it "names no model for a turn that failed while its served ref was unknown" do
      write_session(1, analytics: { "turn_records" => [turn("a", now - 60, status: "failed", model: nil, model_ref: "main:served")] })
      expect(one.turns.map(&:model)).to eq([nil])
    end

    it "names each failure by kind from its summary, else message, else error class, and keeps no line" do
      lines = {
        "host_model_not_found" => { "summary" => "host main rejected the request: HTTP 404: model x not found" },
        "host_rejected" => { "summary" => "rate limited: HTTP 429: SECRET-SUMMARY" },
        "host_error" => { "summary" => "HTTP 503 from host" },
        "timeout" => { "message" => "no first token in 60 s" },
        "host_unreachable" => { "summary" => "can't reach host main (connection refused)" },
        "context_overflow" => { "summary" => "the conversation is too long" },
        "empty_answer" => { "message" => "empty answer twice" },
        "other" => { "error_class" => "EOFError" },
        "none" => {}
      }
      records = lines.map { |kind, failure| turn(kind, now - 60, status: "failed", failure: failure) }
      records << turn("ok", now - 60)
      records << turn("msg", now - 60, status: "failed", failure: { "message" => "SECRET-FAILURE", "error_class" => "X" })
      write_session(1, analytics: { "turn_records" => records })
      kinds = one.turns.to_h { |tc| [tc.id, tc.failure_kind] }
      expect(kinds.slice(*lines.keys)).to eq(lines.keys.to_h { |k| [k, k] })
      expect(kinds.values_at("ok", "msg")).to eq([nil, "other"])
      expect(described_class::FAILURE_KINDS).to eq(lines.keys)
    end

    # The code beside the line wins (a reworded summary keeps its kind); a
    # coarse code and a record from before the code read the line.
    it "names a failure by its error kind first, the line as the fallback" do
      records = [
        turn("stalled", now - 60, status: "failed", failure: { "summary" => "reworded entirely", "error_kind" => "stream_stalled" }),
        turn("server", now - 60, status: "failed", failure: { "summary" => "no status here", "error_kind" => "server" }),
        turn("coarse", now - 60, status: "failed", failure: { "summary" => "HTTP 429 rate limited", "error_kind" => "rate_limited" }),
        turn("old", now - 60, status: "failed", failure: { "summary" => "HTTP 503 from host" })
      ]
      write_session(1, analytics: { "turn_records" => records })

      kinds = one.turns.to_h { |tc| [tc.id, tc.failure_kind] }
      expect(kinds).to eq("stalled" => "timeout", "server" => "host_error", "coarse" => "host_rejected", "old" => "host_error")
      expect(described_class::FAILURE_KINDS).to include(*described_class::KIND_FAILURES.values)
    end

    it "takes its id, and its tool counts from the turn's own tool records" do
      write_session(1, analytics: {
        "turn_records" => [turn("a", now - 60, tool_calls: 99, tool_errors: 99)],
        "tool_records" => [tool("a", "read"), tool("a", "execute", "error", call_index: 2),
                           tool("a", "execute", "error", call_index: 3), tool("a", "grep", no_match: true)]
      })
      tc = one.turns.first
      expect([tc.id, tc.tool_calls, tc.tool_errors]).to eq(["a", 4, 2])
      expect(tc.tool_calls_by_tool).to eq("read" => 1, "execute" => 2, "grep" => 1)
      expect(tc.tool_errors_by_tool).to eq("execute" => 2)
    end
  end

  describe "a turn's own numbers and what it ran with" do
    # The fields SessionMetrics writes, read back by the names it writes them under.
    it "gives them from a record written now" do
      record = turn("a", now - 60, duration_ms: 9000, gen_ms: 7000, generations: 3, retries: 1, prompt_tokens: 900,
                                   prompt_tokens_sum: 2400, cached_tokens_sum: 1500, reprefill_tokens_sum: 200,
                                   completion_tokens: 300, reasoning_tokens: 120, decode_ms: 5000, decode_tokens: 290,
                                   chi_version: "0.222.0", thinking: "high", llm_context: "stale|forget",
                                   toolkit: "lean +web_fetch")
      write_session(1, analytics: { "turn_records" => [record] })
      expect(one.turns.first).to have_attributes(
        duration_ms: 9000, gen_ms: 7000, generations: 3, retries: 1, prompt_tokens_sum: 2400, cached_tokens_sum: 1500,
        reprefill_tokens_sum: 200, completion_tokens: 300, reasoning_tokens: 120, decode_ms: 5000, decode_tokens: 290,
        chi_version: "0.222.0", thinking: "high", llm_context: "stale|forget", toolkit: "lean +web_fetch"
      )
    end

    it "names each as SessionMetrics writes it" do
      metrics = Samagotchi::SessionMetrics.new
      metrics.call(type: :turn_started, session_id: "s", prompt: "p")
      metrics.note_turn_settings(thinking: :high, llm_context: [], toolkit: "full")
      metrics.call(type: :generation_completed, reprefill_tokens: 5000)
      metrics.call(type: :turn_completed)
      written = metrics.snapshot[:turn_records].last.keys
      expect(written).to include(*described_class::RECORD_NUMBERS, *described_class::RECORD_WORDS)
    end

    # Written by 0.221.0's own SessionMetrics#persist, from before the four fields.
    it "reads an older chi's file with nil for what it ran with, and every number it saved" do
      write_session(1, analytics: File.read(File.join(__dir__, "fixtures/session_stats/analytics_0.221.0.json")))
      turn = one.turns.first
      expect(turn.to_h.slice(*described_class::RECORD_WORDS).values).to eq([nil] * 4)
      expect(turn).to have_attributes(
        id: "t-old", status: "completed", model: "m1", context_used_tokens: 2040, tool_calls: 1, duration_ms: 5000,
        gen_ms: 2000, generations: 2, retries: 0, prompt_tokens_sum: 3000, cached_tokens_sum: 0, reprefill_tokens_sum: 300,
        completion_tokens: 80, reasoning_tokens: 0, decode_ms: 1600, decode_tokens: 80, tool_ms: 500, waited_ms: 2500
      )
    end

    it "gives nil, never 0 or a default, for what the record lacks or has garbled" do
      write_session(1, analytics: { "turn_records" => [turn("a", now - 60), turn("b", now - 60, gen_ms: "x", thinking: 3, toolkit: "")] })
      members = described_class::RECORD_NUMBERS + described_class::RECORD_WORDS
      expect(one.turns.map { |t| t.to_h.slice(*members).compact }).to eq([{}, {}])
    end

    it "sums the calls' time, and apart from it the time they waited on an approval" do
      call = lambda do |index, took, duration, **fields|
        tool("a", "execute", call_index: index, started_at: iso(now - 50), completed_at: iso(now - 50 + took),
                             duration_ms: duration, **fields)
      end
      write_session(1, analytics: { "turn_records" => [turn("a", now - 60), turn("b", now - 60)], "tool_records" => [
        call.call(1, 32.5, 2000), # 30.5 s on a card
        call.call(2, 1.0, 1003), # rounding: never below 0, never off another call's wait
        call.call(3, 20.0, 20_000, status: "stopped"), # cut while its card was open: tool time
        tool("a", "read", call_index: 4, duration_ms: 10), # no times
        tool("a", "read", call_index: 5)
      ] })
      expect(one.turns.map { |t| [t.id, t.tool_ms, t.waited_ms] }).to eq([["a", 23_013, 30_500], ["b", 0, 0]])
    end
  end

  describe "tools" do
    it "counts no_match as ok, blocked apart (a toolkit refusal too) and a System 1 allow as auto_allowed" do
      write_session(1, analytics: {
        "turn_records" => [turn("a", now - 60)],
        "tool_records" => [tool("a", "grep", "ok", no_match: true), tool("a", "execute", "error", call_index: 2),
                           tool("a", "write", "blocked", call_index: 3),
                           tool("a", "web_fetch", "blocked", call_index: 4),
                           tool("a", "execute", "ok", call_index: 5, guardrail: { "rule" => "r", "p" => 0.9 })]
      })
      counts = one
      expect(counts.tool_calls_by_tool).to eq("grep" => 1, "execute" => 2, "write" => 1, "web_fetch" => 1)
      expect(counts.tool_errors_by_tool).to eq("execute" => 1)
      expect([counts.blocked, counts.auto_allowed]).to eq([2, 1])
    end
  end

  describe "messages" do
    it "counts a user's input line, not one with a source, an author or a turn start, nor recovery; steers by source" do
      at = iso(now - 60)
      write_session(1, messages: [
        { "role" => "user", "kind" => "input", "content" => "SECRET-PROMPT", "at" => at },
        { "role" => "user", "kind" => "input", "source" => "chi_send", "at" => at },
        { "role" => "user", "kind" => "input", "author" => "p:abc", "at" => at },
        { "role" => "user", "kind" => "input", "turn_start" => true, "at" => at },
        { "role" => "user", "kind" => "recovery", "at" => at },
        { "role" => "user", "kind" => "steer", "source" => "ruby", "at" => at },
        { "role" => "user", "kind" => "steer", "source" => "ruby", "at" => at },
        { "role" => "user", "kind" => "steer", "source" => "check-in", "at" => at }
      ])
      counts = one
      expect(counts.mid_turn_lines).to eq(1)
      expect(counts.steers_by_source).to eq("ruby" => 2, "check-in" => 1)
    end

    it "counts an input line by who wrote it: the owner's written out or with an empty source, not a participant's" do
      at = iso(now - 60)
      write_session(1, messages: [
        { "role" => "user", "kind" => "input", "author" => "owner", "at" => at },
        { "role" => "user", "kind" => "input", "source" => "", "at" => at },
        { "role" => "user", "kind" => "input", "source" => "participant", "at" => at },
        { "role" => "user", "kind" => "input", "source" => "agent:bot", "at" => at }
      ])
      expect(one.mid_turn_lines).to eq(2)
    end
  end

  describe "cards" do
    it "labels approvals once, wide, denied, unanswered and by a parent, by rule" do
      write_session(1, analytics: { "turn_records" => [turn("a", now - 60)] }, cards: cards(
        question("a", rule: "r", answer: { "selected_indices" => [0] }),
        question("a", rule: "r", answer: { "selected_indices" => [1] }),
        question("a", rule: "r", answer: { "selected_indices" => [2] }),
        question("a", rule: "r", answer: { "selected" => ["Deny"] }),
        question("a", rule: "r", cancelled: true),
        question("a", rule: "r", answer: { "selected_indices" => [2], "by" => "parent_agent" }),
        question("a", rule: "r", answer: { "selected_indices" => [0], "by" => "parent_agent" }),
        question("a", rule: nil, answer: { "selected_indices" => [0] }),
        { "type" => "question", "turn_id" => "a", "pending_question" => { "id" => "plain", "question" => "?" } }
      ))
      expect(one.approvals_by_rule).to eq(
        "r" => { "asked" => 7, "once" => 2, "wide" => 1, "denied" => 3, "unanswered" => 1, "by_parent" => 2 },
        described_class::NO_RULE => { "asked" => 1, "once" => 1, "wide" => 0, "denied" => 0, "unanswered" => 0,
                                      "by_parent" => 0 }
      )
    end

    it "adds a version 1 cards.json, or one that isn't JSON, to unreadable and keeps the rest" do
      write_session(1, analytics: { "turn_records" => [turn("a", now - 60)] },
                       cards: cards(question("a", rule: "r"), version: 1))
      write_session(2, analytics: "{broken", cards: "{broken", updated: now - 7200)
      listing = read
      expect(listing.unreadable).to eq(3)
      expect(listing.sessions.map { |s| [s.id, s.turns.size, s.approvals_by_rule] })
        .to eq([[sid(1), 1, {}], [sid(2), 0, {}]])
    end

    it "is at the card cap at 20 questions plus cards (not 19), and at the notice cap at 20 notices" do
      q = Array.new(12) { question("a", rule: "r") }
      c = Array.new(8) { { "type" => "card", "id" => "c", "title" => "SECRET-TITLE", "turn_id" => "a" } }
      n = Array.new(20) { { "type" => "hook_notice", "hook" => "toolkit", "turn_id" => "a" } }
      write_session(1, analytics: { "turn_records" => [turn("a", now - 60)] }, cards: cards(*q, *c))
      write_session(2, analytics: { "turn_records" => [turn("a", now - 60)] }, cards: cards(*q, *c.drop(1), *n),
                       updated: now - 7200)
      first, second = read.sessions
      expect([first.cards_at_cap, first.notices_at_cap]).to eq([true, false])
      expect([second.cards_at_cap, second.notices_at_cap]).to eq([false, true])
    end

    it "counts a model switch's marks in their own cap, and never as a plugin's notices" do
      marks = Array.new(20) { { "type" => "hook_notice", "hook" => "model", "in_turn" => false, "turn_id" => "a" } }
      n = Array.new(19) { { "type" => "hook_notice", "hook" => "toolkit", "turn_id" => "a" } }
      write_session(1, analytics: { "turn_records" => [turn("a", now - 60)] }, cards: cards(*marks, *n))
      counts = read.sessions.first
      expect(counts.notices_at_cap).to be(false)
      expect(counts.hook_notices_by_bundle).to eq("toolkit" => 19)
    end

    it "keys hook notices by bundle, a one-word label as itself, and skips a label with a space" do
      write_session(1, analytics: { "turn_records" => [turn("a", now - 60)] }, cards: cards(
        { "type" => "hook_notice", "hook" => "plugin.rb (bundle skills)", "turn_id" => "a" },
        { "type" => "hook_notice", "hook" => "toolkit", "turn_id" => "a" },
        { "type" => "hook_notice", "hook" => "plugin hook failed", "turn_id" => "a" }
      ))
      expect(one.hook_notices_by_bundle).to eq("skills" => 1, "toolkit" => 1)
    end
  end

  describe "the project" do
    def git(*args)
      out, status = Open3.capture2e("git", "-c", "user.name=x", "-c", "user.email=x@x", "-c", "init.defaultBranch=main",
                                    *args)
      raise "git #{args.join(" ")} failed: #{out}" unless status.success?
    end

    let(:repo) do
      File.join(@tmp, "repo").tap do |dir|
        git("init", "-q", dir)
        git("-C", dir, "commit", "-q", "--allow-empty", "-m", "init")
      end
    end
    let(:repo_root) { Samagotchi::ProjectScope.root_for(repo) }

    it "reads a folder's project (picked_by folder), a worktree's repository, and nil or a folder in no project by the rule" do
      worktree = File.join(@tmp, "repo-wt")
      git("-C", repo, "worktree", "add", "-q", "-b", "wt", worktree)
      sub = File.join(repo, "lib").tap { |dir| FileUtils.mkdir_p(dir) }
      write_session(1, root: repo_root, updated: now - 7200)
      write_session(2, root: "/work/other", updated: now - 60)
      plain = File.join(@tmp, "plain").tap { |dir| FileUtils.mkdir_p(dir) }

      [sub, worktree].each do |folder|
        listing = read(project: folder)
        expect([listing.project.name, listing.picked_by, listing.sessions.map(&:id)]).to eq(["repo", "folder", [sid(1)]])
        expect(listing.projects.map(&:name)).to eq(["other"])
      end
      [nil, plain].each do |folder|
        listing = read(project: folder)
        expect([listing.project.name, listing.picked_by, listing.sessions.map(&:id)]).to eq(["other", "newest", [sid(2)]])
      end
    end

    it "keeps a moved marked project's old sessions by id, but not another project's" do
      old = File.join(@tmp, "old-notes")
      new = File.join(@tmp, "new-notes")
      project_id = "notes-1a2b3c4d"
      FileUtils.mkdir_p(File.join(old, ".chi"))
      File.write(File.join(old, ".chi", "project.yml"), "id: #{project_id}\n")
      FileUtils.mv(old, new)
      write_session(1, root: old, updated: now - 7200, "project_id" => project_id)
      write_session(2, root: new, updated: now - 60, "project_id" => project_id)
      write_session(3, root: "/work/other", updated: now - 30, "project_id" => "other-project")

      listing = read(project: new)
      expect(listing.sessions.map(&:id)).to eq([sid(2), sid(1)])
      expect(listing.projects.map(&:name)).to eq(["other"])
      expect(described_class.summaries(project: new, project_id: project_id).map(&:id)).to eq([sid(2), sid(1)])
    end

    it "counts a copied marked project's sessions as the copy's, and names it as another project" do
      first, copy = %w[notes notes-copy].map do |name|
        File.join(File.realpath(@tmp), name).tap do |dir|
          FileUtils.mkdir_p(File.join(dir, ".chi"))
          File.write(File.join(dir, ".chi", "project.yml"), "id: notes-1a2b3c4d\n")
        end
      end
      write_session(1, root: first, "project_id" => "notes-1a2b3c4d")
      write_session(2, root: copy, "project_id" => "notes-1a2b3c4d")

      counts = [first, copy].map { |dir| read(project: dir).then { |l| [l.sessions.map(&:id), l.projects.map(&:name)] } }
      expect(counts).to eq([[[sid(1)], ["notes-copy"]], [[sid(2)], ["notes"]]])
    end

    it "does not match two nil project ids across different roots" do
      write_session(1, root: "/work/old")
      write_session(2, root: "/work/new")

      expect(described_class.summaries(project: "/work/new").map(&:id)).to eq([sid(2)])
    end

    it "gives a folder's project with no session in the window as itself, empty" do
      write_session(1, root: "/work/other")
      listing = read(project: repo)
      expect([listing.project, listing.picked_by, listing.sessions])
        .to eq([described_class::Project.new(name: "repo", path: Samagotchi::Paths.tilde(repo_root), session_count: 0), "folder", []])
    end

    it "reads every project's sessions, and the ones in none, for :all" do
      write_session(1, root: repo_root, analytics: { "turn_records" => [turn("a", now - 60)] })
      write_session(2, root: "/work/other", updated: now - 7200, first_turn_client_id: "agent:x")
      write_session(3, root: "/work/other", updated: now - 7300)
      nowhere = File.join(@tmp, "plain").tap { |dir| FileUtils.mkdir_p(dir) }
      write_session(4, root: nil, "working_directory" => nowhere, updated: now - 7400)
      write_session(5, root: "/work/other", test_run: true)
      listing = read(project: :all)
      expect([listing.project, listing.picked_by, listing.sessions_capped]).to eq([nil, "all", false])
      expect(listing.sessions.map { |s| [s.id, s.project] })
        .to eq([[sid(1), "repo"], [sid(2), "other"], [sid(3), "other"], [sid(4), nil]])
      expect(listing.projects.map { |p| [p.name, p.session_count] }).to eq([["other", 2], ["repo", 1]])
      expect(read(project: repo).sessions.map(&:project)).to eq(["repo"])
    end

    it "returns from .window the summaries .read counts" do
      write_session(1)
      write_session(2, updated: now - 7300)
      write_session(3, root: "/work/other", updated: now - 9000)
      window = described_class.window(now: now)
      expect(window.summaries.map(&:id)).to eq(read.sessions.map(&:id))
      expect([window.project_root, window.picked_by, window.capped]).to eq([root, "newest", false])
    end

    it "shows the root tilded under the home" do
      home_root = File.join(Dir.home, "proj-x")
      write_session(1, root: home_root)
      expect(read.project.to_h).to eq(name: "proj-x", path: "~/proj-x", session_count: 1)
    end

    describe ".summaries and .present_ids (the listing ctx.sessions.list reads)" do
      def ids(**) = described_class.summaries(**).map(&:id)

      it "keeps a project's sessions (a worktree's too, archived ones included), :none's, or all; never test_run or scratch" do
        worktree = File.join(@tmp, "repo-wt")
        git("-C", repo, "worktree", "add", "-q", "-b", "wt", worktree)
        write_session(1, root: repo_root, updated: now - 10)
        write_session(2, root: nil, "working_directory" => worktree, updated: now - 20)
        write_session(3, root: "/work/other", updated: now - 30)
        nowhere = File.join(@tmp, "plain").tap { |dir| FileUtils.mkdir_p(dir) }
        write_session(4, root: nil, "working_directory" => nowhere, updated: now - 40)
        write_session(5, root: repo_root, test_run: true)
        write_session(6, root: repo_root, scratch: true)
        archived = write_session(7, root: repo_root, updated: now - 50)
        File.write(File.join(sessions_dir, archived, Samagotchi::ArchiveStore::FILE),
                   JSON.generate("archived_at" => iso(now)))

        expect(ids(project: repo_root)).to eq([sid(1), sid(2), sid(7)])
        expect(ids(project: :none)).to eq([sid(4)])
        expect(ids).to eq([sid(1), sid(2), sid(3), sid(4), sid(7)])
        expect(described_class.present_ids.sort).to eq((1..7).map { |n| sid(n) })
      end

      it "with changed_since: parses no file written before it" do
        write_session(1, root: repo_root)
        write_session(2, root: repo_root)
        File.utime(now - 3600, now - 3600, File.join(sessions_dir, "#{sid(1)}.json"))
        File.utime(now, now, File.join(sessions_dir, "#{sid(2)}.json"))
        parsed = []
        allow(Samagotchi::Session).to receive(:summary_from_file).and_wrap_original do |original, path|
          parsed << File.basename(path, ".json")
          original.call(path)
        end

        expect(ids(project: repo_root, changed_since: now - 60)).to eq([sid(2)])
        expect(parsed).to eq([sid(2)])
      end
    end
  end

  describe "the current project (no folder)" do
    def picked(first_turn_client_id: nil, **fields)
      write_session(1, root: "/work/person", updated: now - 7200)
      write_session(2, root: "/work/newest", updated: now - 60, first_turn_client_id: first_turn_client_id, **fields)
      read.project.name
    end

    it "is a session a person started: none, a web tab's or a TUI's id, or a continued link" do
      expect(picked).to eq("newest")
      expect(picked(first_turn_client_id: "web:abc123")).to eq("newest")
      expect(picked(first_turn_client_id: "tui:4242")).to eq("newest")
      # The owner's own words, which another session's model passed on.
      expect(picked(first_turn_client_id: "forward:ab12cd34")).to eq("newest")
      expect(picked(continues: sid(9))).to eq("newest")
    end

    it "is not a delegate's, a schedule's, an agent's or a participant's, nor a delegate, test_run or scratch session" do
      expect(picked(first_turn_client_id: "delegate:abcd1234")).to eq("person")
      expect(picked(first_turn_client_id: "system:schedule:abcd")).to eq("person")
      expect(picked(first_turn_client_id: "agent:claude")).to eq("person")
      expect(picked(first_turn_client_id: "p:abc")).to eq("person")
      expect(picked(delegate: true)).to eq("person")
      expect(picked(test_run: true)).to eq("person")
      expect(picked(scratch: true)).to eq("person")
    end

    it "is the newest session's project when no person started one, and none with no session" do
      expect(read.to_h.slice(:project, :picked_by, :sessions)).to eq(project: nil, picked_by: nil, sessions: [])
      write_session(1, root: "/work/a", updated: now - 7200, first_turn_client_id: "agent:claude")
      write_session(2, root: "/work/b", updated: now - 60, first_turn_client_id: "delegate:abcd1234")
      write_session(3, root: nil, updated: now - 30)
      expect(read.project.name).to eq("b")
    end
  end

  describe "filters and caps" do
    it "leaves test_run and scratch out, and caps sessions after the project filter" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("session.max_count").and_return(2)
      write_session(1, updated: now - 100)
      write_session(2, updated: now - 200)
      write_session(3, updated: now - 300)
      write_session(4, test_run: true, updated: now - 10)
      write_session(5, scratch: true, updated: now - 20)
      # Another project's sessions don't use the cap up.
      6.upto(9) { |n| write_session(n, root: "/work/other", updated: now - (1000 + n), first_turn_client_id: "agent:x") }
      listing = read
      expect([listing.sessions.map(&:id), listing.sessions_capped]).to eq([[sid(1), sid(2)], true])
      expect([listing.project.session_count, listing.projects.map(&:to_h)])
        .to eq([3, [{ name: "other", path: "/work/other", session_count: 4 }]])
    end

    it "reads up to 2,000 sessions when session.max_count allows them" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      { 0 => 2000, 5000 => 2000, 500 => 500 }.each do |max_count, read_at_most|
        allow(Samagotchi::Config).to receive(:get).with("session.max_count").and_return(max_count)
        summary = instance_double(Samagotchi::Session, id: "s", updated_at: iso(now), project_root: root, project_id: nil,
                                                       delegate?: false, first_turn_client_id: nil, test_run: false, scratch: false)
        allow(Samagotchi::Session).to receive(:list).and_return([summary] * 2001)
        window = described_class.window(now: now)
        expect([window.summaries.size, window.capped]).to eq([read_at_most, true])
      end
    end

    it "keeps a session whose analytics.json doesn't read, counting the file" do
      write_session(1, analytics: "[1, 2", messages: [{ "role" => "user", "kind" => "input", "at" => iso(now - 60) }])
      listing = read
      expect([listing.unreadable, listing.sessions.first.mid_turn_lines]).to eq([1, 1])
    end

    it "counts a session file that doesn't read as unreadable" do
      write_session(1)
      File.write(File.join(sessions_dir, "#{sid(2)}.json"), "{broken")
      expect(read.unreadable).to eq(1)
    end
  end

  describe "the session's own members" do
    it "says delegate, chain link, context window, side cost and schedule id" do
      write_session(1, delegate: true, continues: sid(7), first_turn_client_id: "system:schedule:abcd",
                       analytics: { "context" => { "window_tokens" => 262_144 },
                                    "side" => { "cost_sum" => 0.1, "cost_estimate_sum" => 0.05 } })
      write_session(2, updated: now - 7200, first_turn_client_id: "web:x")
      first, second = read.sessions
      expect(first.to_h.slice(:delegate, :chain_link, :context_window, :schedule_id))
        .to eq(delegate: true, chain_link: true, context_window: 262_144, schedule_id: "abcd")
      expect(first.side_cost).to be_within(1e-9).of(0.15)
      expect(second.to_h.slice(:delegate, :chain_link, :context_window, :side_cost, :schedule_id))
        .to eq(delegate: false, chain_link: false, context_window: nil, side_cost: 0.0, schedule_id: nil)
    end

    it "names its parent and the link before it, so a page can sum a tree or a chain" do
      write_session(1, delegate: true, parent_id: sid(3), updated: now - 10)
      write_session(2, continues: sid(3), updated: now - 20)
      write_session(3, updated: now - 30)
      expect(read.sessions.map { |s| [s.id, s.parent_id, s.continues] })
        .to eq([[sid(1), sid(3), nil], [sid(2), nil, sid(3)], [sid(3), nil, nil]])
    end
  end

  describe "privacy" do
    # Every String in +value+ with where it sits: a Data member by name, a
    # Hash's key as :key and its value as :value, an Array's item as :item.
    def strings(value, path = [], &)
      case value
      when String then yield(path, value)
      when Data then value.to_h.each { |member, v| strings(v, path + [member], &) }
      when Hash then value.each { |k, v| strings(k, path + [:key], &) || strings(v, path + [:value], &) }
      when Array then value.each { |v| strings(v, path + [:item], &) }
      end
      nil
    end

    it "has only allowed String members, and no message, title, command, result or failure text" do
      write_session(
        1, first_turn_client_id: "system:schedule:abcd", parent_id: sid(8), continues: sid(9),
           messages: [{ "role" => "user", "kind" => "input", "content" => "SECRET-PROMPT", "at" => iso(now - 60) },
                      { "role" => "tool_response", "content" => "SECRET-RESULT", "tool_call_id" => "c1" }],
           analytics: { "turn_records" => [turn("a", now - 60, status: "failed", chi_version: "0.222.0", thinking: "high",
                                                               llm_context: "none", toolkit: "full",
                                                failure: { "summary" => "SECRET-SUMMARY", "message" => "SECRET-FAILURE" }),
                                           turn("b", now - 60, status: "canceled", cancellation_reason: "hook",
                                                cancelled_by: "loop-guard")],
                        "tool_records" => [tool("a", "execute", "error", params: "SECRET-COMMAND")] },
           cards: cards(question("a", rule: "r", answer: { "selected_indices" => [0], "freeform" => "SECRET-PROMPT" }),
                        { "type" => "hook_notice", "hook" => "a.rb (bundle skills)", "turn_id" => "a", "text" => "SECRET-RESULT" })
      )
      write_session(2, root: "/work/other", updated: now - 7200, first_turn_client_id: "agent:x")
      listing = read
      session = %i[sessions item]
      turn = %i[sessions item turns item]
      allowed = [
        [:since], [:picked_by], %i[project name], %i[project path], %i[projects item name], %i[projects item path],
        *%i[id created_at updated_at model_name schedule_id parent_id continues project].map { |m| session + [m] },
        *%i[tool_calls_by_tool tool_errors_by_tool steers_by_source approvals_by_rule hook_notices_by_bundle]
          .map { |m| session + [m, :key] },
        session + %i[approvals_by_rule value key],
        *%i[id started_at status cancel cancel_bundle model failure_kind chi_version thinking llm_context toolkit]
          .map { |m| turn + [m] },
        *%i[tool_calls_by_tool tool_errors_by_tool].map { |m| turn + [m, :key] }
      ]
      seen = []
      strings(listing) do |path, text|
        seen << path
        expect(allowed).to include(path), "#{path.inspect} => #{text.inspect}"
      end
      expect(seen).to include(turn + [:failure_kind], turn + [:cancel_bundle], session + [:schedule_id],
                              *%i[parent_id continues project].map { |m| session + [m] },
                              *%i[chi_version thinking llm_context toolkit].map { |m| turn + [m] })
      secret_words.each { |word| expect(listing.inspect).not_to include(word) }
    end

    it "pins each value's members" do
      expect(described_class::Listing.members).to eq(%i[project picked_by projects sessions days since sessions_capped
                                                        unreadable])
      expect(described_class::Project.members).to eq(%i[name path session_count])
      expect(described_class::SessionCounts.members).to eq(
        %i[id created_at updated_at model_name delegate chain_link turns tool_calls_by_tool tool_errors_by_tool blocked
           auto_allowed mid_turn_lines steers_by_source approvals_by_rule cards_at_cap hook_notices_by_bundle notices_at_cap
           context_window side_cost schedule_id parent_id continues project]
      )
      expect(described_class::TurnCounts.members).to eq(
        %i[id started_at status cancel cancel_bundle automatic model cost tool_calls tool_errors tool_calls_by_tool
           tool_errors_by_tool failure_kind context_used_tokens duration_ms gen_ms generations retries prompt_tokens_sum
           cached_tokens_sum reprefill_tokens_sum completion_tokens reasoning_tokens decode_ms decode_tokens tool_ms
           waited_ms chi_version thinking llm_context toolkit]
      )
    end
  end
end
