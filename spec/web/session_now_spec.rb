# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

require "samagotchi/owner_lock"
require "samagotchi/web/session_summary"
require "samagotchi/web/push/attention"
require "samagotchi/web/participant_show"
require "samagotchi/web/non_owner_reads"
require "samagotchi/session"
require "samagotchi/bridge/now_line"
require "samagotchi/llm/model_result"

# The cards' line 2 (the summary's `now`): the open question, the running
# turn's step, the last turn's answer or how it ended.
RSpec.describe Samagotchi::Web::SessionNow do
  let(:state_dir) { Dir.mktmpdir("session-now-spec") }
  let(:worker) { Samagotchi::OwnerLock::Owner.new(kind: "worker") }

  after { FileUtils.rm_rf(state_dir) }

  def session(status: "idle")
    Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: "/tmp/proj").tap do |s|
      s.status = status
      s.last_prompt = "fix the parser"
      s.save(state_dir: state_dir)
      FileUtils.mkdir_p(dir(s))
      File.write(File.join(dir(s), "bridge.json"), JSON.generate("port" => 1234))
    end
  end

  def dir(s) = Samagotchi::Session.session_dir(s.id, state_dir: state_dir)

  def now_of(s, owner: worker, status: s.status)
    Samagotchi::Web::SessionSummary.build(s, owner: owner, session_dir: dir(s), status: status)[:now]
  end

  def ended(s, outcome: "completed", ended_at: "2026-12-10T12:01:00.000+00:00", **facts)
    s.last_turn = Samagotchi::LastTurn.new(outcome: outcome, ended_at: ended_at, seconds: 4.0, **facts)
  end

  def now_line(s, last_turn: -> { s.last_turn }, clock: -> { Time.now })
    Samagotchi::Bridge::NowLine.new(dir(s), last_turn: last_turn, clock: clock)
  end

  it "is the summary's last key" do
    expect(Samagotchi::Web::SessionSummary::WEB_KEYS.last).to eq(:now)
  end

  describe "waiting" do
    it "is the question's first line, while its worker is up" do
      s = session(status: "running")
      s.pending_question = Samagotchi::PendingQuestion.new(id: "q1", question: "Which design: A (cache) or B?\nMore words",
                                                           created_at: "2026-12-10T12:00:00Z")
      expect(now_of(s)).to eq(phase: "waiting", text: "Which design: A (cache) or B?", kind: "question",
                              at: "2026-12-10T12:00:00Z")
      expect(now_of(s, owner: nil)).not_to include(phase: "waiting")
    end

    it "is an approval's tool and command (string keys after a load), else its path" do
      s = session(status: "running")
      s.pending_question = Samagotchi::PendingQuestion.new(id: "q1", kind: "approval", question: "Approve?",
                                                           approval: { "tool" => "execute", "command" => "rake db:reset" })
      expect(now_of(s)).to include(phase: "waiting", text: "approve: execute `rake db:reset`", kind: "approval")

      s.pending_question = Samagotchi::PendingQuestion.new(id: "q2", kind: "approval", question: "Approve?",
                                                           approval: { tool: "write", paths: ["/etc/hosts"] })
      expect(now_of(s)[:text]).to eq("approve: write `/etc/hosts`")

      # A blank command falls through to the path, a blank path list to the label.
      s.pending_question = Samagotchi::PendingQuestion.new(id: "q3", kind: "approval", question: "Approve?",
                                                           approval: { "tool" => "execute", "command" => " ", "paths" => ["/tmp/x"] })
      expect(now_of(s)[:text]).to eq("approve: execute `/tmp/x`")
      s.pending_question = Samagotchi::PendingQuestion.new(id: "q4", kind: "approval", question: "Approve?",
                                                           approval: { "tool" => "mcp", "command" => "", "paths" => [""], "label" => "Search" })
      expect(now_of(s)[:text]).to eq("approve: mcp `Search`")
    end

    it "is the step-limit question between turns too" do
      s = session
      ended(s)
      s.pending_question = Samagotchi::PendingQuestion.new(
        id: "q1", kind: "continue", question: "The turn ran out of iterations (50 steps) before it answered. Continue it?\nPrompt: x"
      )
      expect(now_of(s)).to include(phase: "waiting", kind: "continue",
                                   text: "The turn ran out of iterations (50 steps) before it answered. Continue it?")
    end
  end

  describe "running" do
    it "is the step now.json names while the Bridge is up, else working" do
      s = session(status: "running")
      line = now_line(s)
      line.call({ type: :turn_started, turn_id: "t1" })
      expect(now_of(s)).to include(phase: "running", text: nil)

      line.call({ type: :tool_call_started, iteration: 1, tool: "execute", title: "rspec spec/foo_spec.rb" })
      expect(now_of(s)).to include(phase: "running", text: "rspec spec/foo_spec.rb", tool: "execute")
      # A one-turn run (no Bridge): the state alone.
      expect(now_of(s, owner: Samagotchi::OwnerLock::Owner.new(kind: "one_shot"))).to eq(phase: "running", text: nil, tool: nil, at: nil)
    end

    it "reads the same twice (no clock in it: the hub sends no event for it)" do
      s = session(status: "running")
      now_line(s).call({ type: :turn_started, turn_id: "t1" })
      first = now_of(s)
      sleep 0.01 # sleep-ok: the wall clock moves between the two builds
      expect(now_of(s)).to eq(first)
    end
  end

  describe "done" do
    it "is the answer's sentence only for the turn last_turn names" do
      s = session
      ended(s)
      now_line(s).call({ type: :turn_completed, turn_id: "t1", result: Samagotchi::LLM::ModelResult.new(text: "Tests pass now.") })
      expect(now_of(s)).to eq(phase: "done", text: "Tests pass now.", at: "2026-12-10T12:01:00.000+00:00")
    end

    it "is nothing while the session file still has the turn before (now.json is written before the save)" do
      s = session
      ended(s, ended_at: "2026-12-10T11:00:00.000+00:00")
      newer = Samagotchi::LastTurn.new(outcome: "completed", ended_at: "2026-12-10T12:01:00.000+00:00")
      now_line(s, last_turn: -> { newer }).call({ type: :turn_completed, turn_id: "t2",
                                                  result: Samagotchi::LLM::ModelResult.new(text: "Tests pass now.") })
      expect(now_of(s)).to be_nil
    end

    it "gives way to the next turn: running, even before the worker writes its start" do
      s = session
      ended(s)
      now_line(s).call({ type: :turn_completed, turn_id: "t1", result: Samagotchi::LLM::ModelResult.new(text: "Tests pass now.") })
      s.status = "running"
      expect(now_of(s)).to include(phase: "running", text: nil)
    end

    it "stays with no worker (the idle line until the next turn)" do
      s = session
      ended(s)
      now_line(s).call({ type: :turn_completed, turn_id: "t1", result: Samagotchi::LLM::ModelResult.new(text: "Tests pass now.") })
      expect(now_of(s, owner: nil)).to include(phase: "done", text: "Tests pass now.")
    end
  end

  it "says how a failed or canceled turn ended, and nothing for a session with no turn" do
    s = session
    expect(now_of(s)).to be_nil
    ended(s, outcome: "failed", error_kind: "rate_limit")
    expect(now_of(s)).to eq(phase: "failed", text: "rate limit", at: "2026-12-10T12:01:00.000+00:00")
    ended(s, outcome: "canceled", stopped_by: "loop-guard", cancel_reason: "hook")
    expect(now_of(s)).to include(phase: "canceled", text: "loop-guard")
    # A plain Stop's reason is a code: no words.
    ended(s, outcome: "canceled", cancel_reason: "manual")
    expect(now_of(s)).to include(phase: "canceled", text: nil)
  end

  describe "owner only" do
    let(:secret) { "approve: execute `rake db:reset`" }

    def summary
      s = session(status: "running")
      s.pending_question = Samagotchi::PendingQuestion.new(id: "q1", kind: "approval", question: "Approve?",
                                                           approval: { "tool" => "execute", "command" => "rake db:reset" })
      Samagotchi::Web::SessionSummary.build(s, owner: worker, session_dir: dir(s))
    end

    it "never reaches a push's text" do
      built = summary
      expect(built[:now][:text]).to eq(secret)
      %w[question approval continue card failed done verdict].each do |reason|
        expect(Samagotchi::Web::Push::Attention.text(built, reason).join(" ")).not_to include("rake db:reset")
      end
    end

    it "never reaches what a participant reads" do
      built = summary
      # NonOwnerReads builds new hashes from named fields: a summary handed in loses its line.
      expect(JSON.generate(Samagotchi::Web::NonOwnerReads.timing(built))).not_to include("rake db:reset")
      # The participant's session (ParticipantShow#participant_session_json) is built from named fields.
      source = File.read(File.expand_path("../../lib/samagotchi/web/participant_show.rb", __dir__))
      body = source[/def participant_session_json.*?\n      end\n/m]
      expect(body).not_to be_nil
      expect(body).not_to match(/\bnow\b|SessionSummary\.build|session_to_json/)
    end
  end
end
