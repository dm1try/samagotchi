# frozen_string_literal: true

require "spec_helper"
require "json"
require "samagotchi/running_now/job"
require "samagotchi/running_now/words"

RSpec.describe Samagotchi::RunningNow::Words do
  def job(id: "turn:t1", **fields) = Samagotchi::RunningNow::Job.new(id: id, backend: :thread, actor: "client", label: "Turn: x", **fields)
  def row(job, jobs: [], **opts) = described_class.row(job, jobs: [job, *jobs], **opts)

  it "says a time as the shared table has it" do
    table = JSON.parse(File.read(File.expand_path("../shared/running_now.json", __dir__))).fetch("times")

    table.each { |line| expect(described_class.time(line["elapsed_ms"])).to eq(line["text"]) }
    expect(described_class.time(nil)).to eq("")
  end

  describe "what a turn does" do
    let(:id) { "20261223101500-1a2b3c4d" }
    let(:child) { "9d0e1f2a-4567-4890-abcd-ef0123456789" }

    def task(label, **fields) = job(id: "task:#{id}", label: label, **fields)

    it "is its step, or nothing before the first" do
      expect(row(job(step: 6))).to include(detail: "step 6", waits: false)
      expect(row(job)).to include(detail: "", waits: false)
    end

    it "is the task it waits for: by its command, cut to 60 characters, or by its short id when it isn't listed" do
      waiting = job(waits_for: "task:#{id}", step: 3)

      expect(row(waiting, jobs: [task("npm test")])).to include(detail: "waits for task npm test", waits: true, link_session_id: nil)
      expect(row(waiting, jobs: [task("x" * 80)])[:detail]).to eq("waits for task #{"x" * 59}…")
      expect(row(waiting)[:detail]).to eq("waits for task 1a2b3c4d")
      expect(row(waiting, jobs: [task("task 1a2b3c4d", unreadable: true)])[:detail]).to eq("waits for task 1a2b3c4d")
    end

    it "is the delegate it waits for, linked when its whole id is known" do
      expect(row(job(waits_for: "session:#{child}"))).to include(detail: "waits for delegate 9d0e1f2a", waits: true, link_session_id: child)
      expect(row(job(waits_for: "session:9d0e"))).to include(detail: "waits for delegate 9d0e", link_session_id: nil)
      expect(row(job(waits_for: "delegate"))).to include(detail: "waits for a delegate", waits: true, link_session_id: nil)
    end

    it "calls a session it only asked a session, not a delegate" do
      ask = job(id: "step:t1:2.0", parent: "turn:t1", waits_for: "session:#{child}", tool: "ask_session")

      expect(row(job(waits_for: "session:#{child}"), jobs: [ask])).to include(detail: "waits for session 9d0e1f2a", link_session_id: child)
      expect(row(job(waits_for: "session"))).to include(detail: "waits for a session", link_session_id: nil)
    end

    it "is the answer it waits for, here or in the session the question was passed to" do
      expect(row(job(waits_for: "answer"))).to include(detail: "waits for your answer", waits: true)
      expect(row(job(waits_for: "relay:#{child}"))).to include(detail: "waits for an answer in 9d0e1f2a", waits: true, link_session_id: child)
    end
  end

  it "says who started a step and what ran it; a command is code" do
    step = job(id: "step:t1:6.1", parent: "turn:t1", label: "ruby bench/import.rb", tool: "execute", elapsed_ms: 22_000)

    expect(row(step)).to include(label: "ruby bench/import.rb", code: true, detail: "execute, started by the model", parent: "turn:t1")
    expect(row(step.with(tool: "web_fetch"))).to include(code: false, detail: "web_fetch, started by the model")
  end

  it "says who sent a `!` command, and spells it with a space however it was typed" do
    typed = job(id: "command:c1", label: "!bundle install")

    expect(row(typed)).to include(label: "! bundle install", code: true, detail: "started by you, the next message waits for it")
    expect(row(typed.with(label: "!   ls"))[:label]).to eq("! ls")
    expect(row(typed.with(actor: "p:g1"))[:detail]).to eq("started by p:g1, the next message waits for it")
  end

  it "keeps a task chi can't vouch for apart from one that runs" do
    task = job(id: "task:20261223093000-9c0d1e2f", actor: "model", label: "npm run dev", pid: 7, stop: true)

    expect(row(task)).to include(code: true, detail: "task, started by the model", state: "running", stop: true, pid: 7)
    expect(row(task.with(actor: "client"))[:detail]).to eq("task, started by you")
    expect(row(task.with(state: :unknown))).to include(code: true, detail: "task, may still be running", state: "unknown")
    expect(row(task.with(state: :unknown, unreadable: true, label: "task 9c0d1e2f")))
      .to include(label: "task 9c0d1e2f", code: false, detail: "task, record unreadable")
  end

  it "gives no stop without a worker, and says how to get one on what surely runs" do
    task = job(id: "task:20261223093000-9c0d1e2f", actor: "model", label: "npm run dev", stop: true)

    expect(row(task, live: false)).to include(stop: false, detail: "task, started by the model; start the session to stop it")
    expect(row(task.with(state: :unknown), live: false)).to include(stop: false, detail: "task, may still be running")
  end

  it "names the bundle whose setup runs" do
    expect(row(job(id: "init:mcp-1", actor: "mcp", label: "starting servers")))
      .to include(label: "starting servers", code: false, detail: "setup of mcp", stop: false)
  end
end
