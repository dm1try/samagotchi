# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"
require "samagotchi/work_mark"
require "support/task_dirs"

RSpec.describe Samagotchi::WorkMark do
  include TaskDirs

  let(:runtime) { Samagotchi::Tools::TaskRuntime }
  let(:running_tasks) { Samagotchi::SessionManager::RunningTasks }
  let(:session_dir) { Dir.mktmpdir("work-mark") }
  let(:file) { File.join(session_dir, "work.json") }
  let(:messages) { [] }
  let(:pid) { 4711 }

  around { |example| with_task_dir { example.run } }
  after { FileUtils.rm_rf(session_dir) }

  def mark = @mark ||= described_class.new(session_dir: session_dir, messages: -> { messages }, pid: pid)

  def start
    record, = runtime.create_task("sleep 30")
    messages << { role: "tool_response", content: "[task_create]\ntask_id: #{record.id}\nstatus: running" }
    record.id
  end

  def saved = JSON.parse(File.read(file))

  describe "#tick" do
    it "writes the running tasks' ids, and nothing else of them, on its first look" do
      ids = [start, start]

      mark.tick

      expect(saved).to eq("pid" => 4711, "tasks" => ids)
    end

    it "writes once for the same ids, again as one ends, and removes the file with the last" do
      first = start
      second = start
      mark.tick
      expect(Samagotchi::AtomicFile).not_to receive(:write)
      mark.tick
      RSpec::Mocks.space.proxy_for(Samagotchi::AtomicFile).reset

      runtime.stop_task(first, by: "user")
      mark.tick
      expect(saved["tasks"]).to eq([second])
      runtime.stop_task(second, by: "user")
      mark.tick
      expect(File.exist?(file)).to be(false)
    end

    it "looks at the conversation again after a turn or a ! command only" do
      mark.tick
      id = start
      mark.tick
      expect(File.exist?(file)).to be(false)

      mark.observe(type: :tool_call_completed)
      mark.tick
      expect(File.exist?(file)).to be(false)
      mark.observe(type: :command_ran)
      mark.tick
      expect(saved["tasks"]).to eq([id])

      messages.clear
      mark.observe(type: :turn_started)
      mark.tick
      expect(File.exist?(file)).to be(false)
    end

    it "finds the user's own ! line that moved to a task" do
      record, = runtime.create_task("sleep 30")
      mark.tick
      messages << { role: "user", content: "! sleep 30", task_id: record.id }
      mark.observe(type: :command_ran)
      mark.tick

      expect(saved["tasks"]).to eq([record.id])
    end

    it "leaves out a task chi can't tell about, but asks again" do
      id = start
      real = running_tasks.read_task(id, root: Dir.pwd)
      allow(running_tasks).to receive(:read_task).and_return(real.with(kind: :unverified), real)

      mark.tick
      expect(File.exist?(file)).to be(false)
      mark.tick
      expect(saved["tasks"]).to eq([id])
    end

    it "reads no record with no task, nor of one that ended before" do
      mark.tick
      id = start
      runtime.stop_task(id, by: "user")
      mark.observe(type: :turn_started)
      mark.tick
      expect(running_tasks).not_to receive(:read_task)

      mark.tick
    end

    it "removes what an older worker left once no task runs, and takes over one that does" do
      File.write(file, JSON.generate(pid: 1, tasks: ["20261223093000-9c0d1e2f"]))
      mark.tick
      expect(File.exist?(file)).to be(false)

      id = start
      File.write(file, JSON.generate(pid: 1, tasks: [id]))
      described_class.new(session_dir: session_dir, messages: -> { messages }, pid: pid).tick
      expect(saved).to eq("pid" => 4711, "tasks" => [id])
    end

    it "keeps the file and looks again when a look fails: logged, never raised" do
      id = start
      mark.tick
      failing = true
      broken = described_class.new(session_dir: session_dir, pid: pid,
                                   messages: -> { failing ? raise("no messages") : messages })
      Samagotchi::Degrade.reset!
      expect(Samagotchi::Log).to receive(:warn).with(:worker, "work_mark_failed", hash_including(error: "RuntimeError")).once

      expect { broken.tick }.not_to raise_error
      expect(saved["tasks"]).to eq([id])
      failing = false
      runtime.stop_task(id, by: "user")
      broken.tick
      expect(File.exist?(file)).to be(false)
    end

    it "never refreshes a record" do
      start
      expect(runtime).not_to receive(:get_record)

      mark.tick
    end
  end

  describe ".read" do
    def write(data) = File.write(file, data.is_a?(String) ? data : JSON.generate(data))

    def read(pid: 4711, left: ->(_ids) { raise "asked for the tasks of a live worker" })
      described_class.read(session_dir, pid: pid, left: left)
    end

    it "counts the ids of the worker that holds the session" do
      write(pid: 4711, tasks: %w[a b])

      expect(read).to eq(2)
    end

    it "asks about the tasks a gone worker left: no worker now, or another one" do
      asked = []
      left = lambda do |ids|
        asked << ids
        1
      end
      write(pid: 1, tasks: %w[a b])

      expect([read(left: left), read(pid: nil, left: left)]).to eq([1, 1])
      expect(asked).to eq([%w[a b], %w[a b]])
      write(tasks: %w[a])
      expect(read(pid: nil, left: left)).to eq(1)
    end

    it "is nil for a missing file, a broken one and one with no ids" do
      expect(read).to be_nil
      ["{", "[]", "", { pid: 4711, tasks: [] }, { pid: 4711, tasks: "a" }, { pid: 4711, tasks: [1, nil] }].each do |data|
        write(data)
        expect(read).to be_nil
      end
    end
  end

  describe ".still_running" do
    it "counts the tasks that go on in the session's folder, by the chip's rule; nil for none" do
      first = start
      second = start
      root = Dir.pwd
      expect(described_class.still_running([first, second, "gone"], root: root)).to eq(2)

      runtime.stop_task(first, by: "user")
      expect(described_class.still_running([first, second], root: root)).to eq(1)
      runtime.stop_task(second, by: "user")
      expect(described_class.still_running([first, second], root: root)).to be_nil
      expect(described_class.still_running([first], root: "")).to be_nil
    end
  end
end
