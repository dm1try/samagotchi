# frozen_string_literal: true

require "spec_helper"
require "json"
require "samagotchi/background_thread"
require "samagotchi/bridge/turn_accumulator"
require "samagotchi/running_now"
require "samagotchi/running_now/init"
require "samagotchi/running_now/services"
require "samagotchi/running_now/shell"
require "samagotchi/running_now/threads"
require "samagotchi/running_now/turn"
require "samagotchi/session"
require "samagotchi/tool_activity"
require "samagotchi/tool_row_fields"
require "samagotchi/turn_state"

RSpec.describe Samagotchi::RunningNow do
  let(:job_class) { Samagotchi::RunningNow::Job }

  def job(id, **fields) = job_class.new(id: id, backend: :thread, actor: "model", label: id, **fields)
  def result(outcome, **fields) = Samagotchi::RunningNow::StopResult.new(outcome: outcome, **fields)

  # The contract the page is built on: the same situations, through the real
  # sources, give the fixture's answers to the byte.
  describe "the shared contract" do
    let(:fixture) { JSON.parse(File.read(File.expand_path("shared/running_now.json", __dir__))) }
    let(:now) { Time.iso8601("2026-12-23T12:00:00Z") }
    let(:accumulator) { Samagotchi::Bridge::TurnAccumulator.new(clock: -> { @clock }) }
    let(:records) { {} }
    let(:services) { [] }
    let(:gate) { Thread::Queue.new }
    let(:threads) { [] }
    let(:running_now) do
      described_class.new(
        sources: {
          turn: described_class::Turn.new(current: -> { accumulator.current_turn }, running: -> { true }, now: -> { now },
                                          controller: -> { Samagotchi::CancellationController.new }, cancel: ->(*) { true }),
          command: described_class::Shell.new(running: -> { accumulator.running_command }, stop: ->(_) { true },
                                              stopping: ->(_) { true }, now: -> { now }),
          task: described_class::Tasks.new(own_ids: -> { records.keys }, now: -> { now }),
          init: described_class::Init.new(tasks: -> { [] })
        },
        services: described_class::Services.new(services: -> { services }),
        threads: described_class::Threads.new(list: -> { threads })
      )
    end

    before do
      @clock = 0.0
      allow(Samagotchi::SessionManager::RunningTasks).to receive(:read_task) { |id, root:| records.fetch(id) if root }
    end

    after do
      gate.close
      threads.each { |thread| join!(thread, "a named thread") }
    end

    def ago(ms) = (now - (ms / 1000.0)).iso8601(3)

    def turn(id, prompt, ms)
      accumulator.call(type: :turn_started, prompt: prompt, turn_id: id, origin: { client_id: "web:1" }, at: ago(ms))
    end

    def tool(name, iteration, index, call)
      accumulator.call(type: :generation_started, iteration: iteration)
      accumulator.call(type: :tool_call_started, iteration: iteration, call_index: index, tool: name,
                       params: Samagotchi::ToolActivity.tool_activity_params(name, call),
                       **Samagotchi::ToolRowFields.for(name, call, cwd: Dir.pwd))
    end

    def task(id, command, ms, pid: nil, kind: :running, by: nil, stop_by: nil)
      record = command && Samagotchi::Tools::TaskRecord.from_file("id" => id, "command" => command, "status" => "running", "pid" => pid,
                                                                  "started_at" => ago(ms), "handed_over_by" => by,
                                                                  "stop_requested_by" => stop_by)
      records[id] = Samagotchi::SessionManager::RunningTasks::Reading.new(kind: kind, record: record)
    end

    def background(*names)
      names.each { |name| threads << Samagotchi::BackgroundThread.start(name, area: :worker, kind: :one_shot) { gate.pop } }
    end

    def expect_answer(name, live: true, **list)
      answer = { session_id: "0123abcd-4567-4890-abcd-ef0123456789", live: live, **list }
      expect(JSON.parse(JSON.generate(answer))).to eq(fixture["answers"].fetch(name))
      expect((answer[:jobs] + answer[:services]).map { |row| row.keys.map(&:to_s) }.uniq).to eq([fixture["answers"][name]["jobs"].first.keys])
    end

    it "a turn waits for a task" do
      turn("t-1", "fix the flaky spec", 192_000)
      tool("task_wait", 4, 0, { content: "20261223101500-1a2b3c4d" })
      @clock = 100.0
      task("20261223101500-1a2b3c4d", "npm test", 190_000, pid: 4242)
      background("context-poller", "bridge-accept", "idle_scheduler")

      expect_answer("a turn waits for a task", **running_now.list)
    end

    it "a turn runs a step" do
      turn("t-2", "why is the import slow?", 41_000)
      tool("execute", 6, 1, { content: "ruby bench/import.rb" })
      @clock = 22.0
      background("bridge-accept", "idle_scheduler")

      expect_answer("a turn runs a step", **running_now.list)
    end

    it "a ! command is stopping" do
      accumulator.call(type: :command_started, command_id: "c-1", client_id: "web:1", line: "!bundle install", at: ago(34_000))
      background("bridge-accept", "idle_scheduler")

      expect_answer("a ! command is stopping", **running_now.list)
    end

    it "a ! command that moved to a task" do
      task("20261223101500-3f9a2c1d", "bundle install", 150_000, pid: 48_377, by: "shell")
      background("bridge-accept", "idle_scheduler")

      expect_answer("a ! command that moved to a task", **running_now.list)
    end

    it "an unknown task" do
      task("20261217081500-5e6f7a8b", "npm run dev", 525_600_000, pid: 99, kind: :unverified)
      task("20261223093000-9c0d1e2f", nil, 0, kind: :unreadable)
      background("bridge-accept")

      expect_answer("an unknown task", **running_now.list)
    end

    it "a task is stopping" do
      task("20261223113000-4d5e6f7a", "npm run dev", 90_000, pid: 48_377, stop_by: "user")
      background("bridge-accept", "idle_scheduler")

      expect_answer("a task is stopping", **running_now.list)
    end

    it "counts the tasks of each answer as the page's chip does (task_counts)" do
      counts = fixture["answers"].transform_values do |answer|
        rows = answer["jobs"].map { |row| job(row["id"], state: row["state"].to_sym) }
        described_class::Tasks.counted(rows).size
      end

      expect(counts).to eq(fixture["task_counts"])
    end

    it "a service beside a task" do
      task("20261223111500-7a8b9c0d", "npm run build", 50_000, pid: 48_377)
      services << { id: "mcp:chrome", bundle: "mcp", label: "chrome", pid: 47_100, elapsed_ms: 4_320_000 }
      background("bridge-accept", "idle_scheduler")

      expect_answer("a service beside a task", **running_now.list)
    end

    it "no worker: the session's tasks from disk" do
      task("20261223101000-3a4b5c6d", "npm run build", 260_000, pid: 48_377)
      message = { role: "tool_response", content: "[task_create]\ntask_id: 20261223101000-3a4b5c6d\nstatus: running" }
      session = instance_double(Samagotchi::Session, working_directory: "/work/here", messages: [message])

      expect_answer("no worker", live: false, **described_class.saved(session, now: -> { now }))
      expect(Samagotchi::SessionManager::RunningTasks).to have_received(:read_task).with("20261223101000-3a4b5c6d", root: "/work/here")
      expect(described_class.saved(instance_double(Samagotchi::Session, working_directory: nil, messages: [message])))
        .to eq(jobs: [], services: [], other_threads: [])
    end
  end

  describe "#list" do
    let(:sources) { { turn: double(jobs: []), command: double(jobs: []), task: double(jobs: []), init: double(jobs: []) } }
    let(:threads) { instance_double(Samagotchi::RunningNow::Threads, names: ["bridge"]) }
    let(:services) { double(jobs: []) }
    let(:running_now) { described_class.new(sources: sources, services: services, threads: threads) }

    def ids(**) = running_now.list(**)[:jobs].map { |row| row[:id] }

    it "gives the turn, its steps, the command, the tasks and the setups, each source in its own order" do
      allow(sources[:init]).to receive(:jobs).and_return([job("init:a")])
      allow(sources[:task]).to receive(:jobs).and_return([job("task:1"), job("task:2")])
      allow(sources[:command]).to receive(:jobs).and_return([job("command:c")])
      allow(sources[:turn]).to receive(:jobs).and_return([job("turn:t"), job("step:t:1.0", parent: "turn:t", elapsed_ms: 2001)])

      expect(ids).to eq(%w[turn:t step:t:1.0 command:c task:1 task:2 init:a])
    end

    it "draws a step only once it has run over 2 s, and never one that is the turn's wait" do
      step = ->(ms, **fields) { job("step:t:1.0", parent: "turn:t", elapsed_ms: ms, **fields) }
      jobs = ->(turn, *steps) { allow(sources[:turn]).to receive(:jobs).and_return([turn, *steps]) }

      jobs.call(job("turn:t"), step.call(2000))
      expect(ids).to eq(%w[turn:t])
      jobs.call(job("turn:t"), step.call(nil))
      expect(ids).to eq(%w[turn:t])
      jobs.call(job("turn:t", waits_for: "task:1"), step.call(9000, waits_for: "task:1"))
      expect(ids).to eq(%w[turn:t])
      # The call that asks (an approval, a question) hasn't gone on yet.
      ["answer", "relay:p1"].each do |waits_for|
        jobs.call(job("turn:t", waits_for: waits_for), step.call(9000))
        expect(ids).to eq(%w[turn:t])
      end
    end

    it "keeps the other sources' lines when one raises, with one log line" do
      allow(sources[:turn]).to receive(:jobs).and_return([job("turn:t")])
      allow(sources[:task]).to receive(:jobs).and_raise(IOError, "disk gone")
      expect(Samagotchi::Log).to receive(:warn).with(:bridge, "running_now_source_failed", hash_including(source: :task)).once

      expect(ids).to eq(%w[turn:t])
    end

    it "is no empty list when a source raised and nothing else runs: nobody knows" do
      allow(sources[:task]).to receive(:jobs).and_raise(IOError, "disk gone")

      expect { running_now.list }.to raise_error(described_class::Unreadable, "could not read what is running")
    end

    it "keeps services apart: a failed read of the tasks is still one, with a service running" do
      allow(services).to receive(:jobs).and_return([job("service:mcp:chrome")])
      expect(running_now.list).to include(jobs: [], services: [include(id: "service:mcp:chrome", stop: false)])
      allow(sources[:task]).to receive(:jobs).and_raise(IOError, "disk gone")

      expect { running_now.list }.to raise_error(described_class::Unreadable)
    end

    it "keeps the jobs when the services can't be read, with one log line" do
      allow(sources[:task]).to receive(:jobs).and_return([job("task:1")])
      allow(services).to receive(:jobs).and_raise(IOError, "gone")
      expect(Samagotchi::Log).to receive(:warn).with(:bridge, "running_now_source_failed", hash_including(source: :service)).once

      expect(running_now.list).to include(jobs: [include(id: "task:1")], services: [])
    end

    it "names chi's own threads, without the asking one and those with a line" do
      allow(sources[:init]).to receive(:jobs).and_return([job("init:a")])

      expect(running_now.list(except: Thread.current)[:other_threads]).to eq(["bridge"])
      expect(threads).to have_received(:names).with(shown: ["init:a"], except: Thread.current)
    end
  end

  describe "#stop" do
    let(:turn) { instance_double(Samagotchi::RunningNow::Turn) }
    let(:shell) { instance_double(Samagotchi::RunningNow::Shell) }
    let(:tasks) { instance_double(Samagotchi::RunningNow::Tasks) }
    let(:running_now) do
      described_class.new(sources: { turn: turn, command: shell, task: tasks, init: double(jobs: []) },
                          services: nil, threads: nil)
    end

    def stop(id) = running_now.stop(id).outcome

    it "asks the source the id names with the raw id, a turn as the user" do
      allow(turn).to receive(:stop).with("t-1", reason: :user).and_return(result(:requested))
      allow(shell).to receive(:stop).with("c:1").and_return(result(:requested))
      allow(tasks).to receive(:stop).with("20261223101500-1a2b3c4d").and_return(result(:stopped))

      expect(%w[turn:t-1 command:c:1 task:20261223101500-1a2b3c4d].map { |id| stop(id) }).to all(eq(:requested))
    end

    {
      stopped: :requested, not_running: :not_running, not_found: :not_running, turn_mismatch: :not_running, cancel_failed: :not_running,
      unavailable: :not_stoppable, not_verified: :not_stoppable, failed: :failed
    }.each do |outcome, answer|
      it "says #{answer} for a source's #{outcome}" do
        allow(tasks).to receive(:stop).and_return(result(outcome, error: "why"))

        expect(running_now.stop("task:1")).to have_attributes(outcome: answer, error: "why")
      end
    end

    it "never asks a source for what has no stop: a step, a setup, a service, an unknown prefix, no raw id" do
      expect(%w[step:t-1:6.1 init:mcp-1 service:mcp:chrome thread:x nope turn: turn command: task:].push("").map { |id| stop(id) }).to all(eq(:not_stoppable))
    end
  end
end
