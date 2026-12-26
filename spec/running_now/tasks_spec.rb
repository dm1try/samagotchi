# frozen_string_literal: true

require "spec_helper"
require "samagotchi/running_now/tasks"
require "support/task_dirs"

RSpec.describe Samagotchi::RunningNow::Tasks do
  include TaskDirs

  let(:runtime) { Samagotchi::Tools::TaskRuntime }
  let(:ids) { [] }
  let(:source) { described_class.new(own_ids: -> { ids }) }

  around { |example| with_task_dir { example.run } }

  def start(command = "sleep 30")
    record, = runtime.create_task(command)
    ids << record.id
    record
  end

  def hand_record(**fields)
    id = runtime.generate_task_id
    data = { "id" => id, "command" => "sleep 40", "status" => "running" }.merge(fields.transform_keys(&:to_s))
    runtime.write_record(Samagotchi::Tools::TaskRecord.from_file(data))
    ids << id
    id
  end

  def record_files = Dir.glob("tmp/tasks/*/*").to_h { |path| [path, [File.read(path), File.mtime(path)]] }

  describe "#jobs" do
    it "gives a running task its command, time, pid and stop; it blocks nothing" do
      record = start("sleep 30 # build")
      started = Time.iso8601(record.started_at)
      source = described_class.new(own_ids: -> { ids }, now: -> { started + 65 })

      expect(source.jobs).to contain_exactly(have_attributes(
        id: "task:#{record.id}", backend: :process, actor: "model", label: "sleep 30 # build",
        state: :running, elapsed_ms: 65_000, pid: record.pid, stop: true, blocks: nil, parent: nil
      ))
    end

    it "gives the user's own ! line that became a task as the user's" do
      record = start
      runtime.write_record(record.with(handed_over_by: "shell"))

      expect(source.jobs.map(&:actor)).to eq(["client"])
      runtime.write_record(record.with(handed_over_by: "execute"))
      expect(source.jobs.map(&:actor)).to eq(["model"])
    end

    it "leaves out another conversation's task, an ended one and one whose process is gone" do
      start
      ids.clear
      hand_record(pid: nil)
      hand_record(pid: 1, status: "completed")
      ids << "20261004120000-0a1b2c3d"

      expect(source.jobs).to eq([])
    end

    it "calls an unverified and an unreadable one unknown: no stop, no pid" do
      record = start
      ids.clear
      hand_record(pid: record.pid, stop_requested_by: "user")
      broken = hand_record(pid: record.pid)
      File.write("tmp/tasks/#{broken}/task.json", "{")

      expect(source.jobs).to match([
        have_attributes(state: :unknown, label: "sleep 40", stop: false, pid: nil, unreadable: false),
        have_attributes(state: :unknown, label: "task #{broken[-8..]}", stop: false, pid: nil, elapsed_ms: nil,
                        unreadable: true)
      ])
    end

    it "says stopping once a stop was asked for" do
      record = start
      runtime.write_record(record.with(stop_requested_by: "user"))

      expect(source.jobs.map(&:state)).to eq([:stopping])
    end

    # The worker's folder deleted under it (a removed worktree): Dir.pwd raises there.
    context "when the folder is gone" do
      let(:source) { described_class.new(own_ids: -> { ids }, root: -> { raise Errno::ENOENT, "getcwd" }) }

      it "is empty for a conversation that started no task: the folder is not asked" do
        expect(source.jobs).to eq([])
      end

      it "still raises for one that did: nobody knows whether they run" do
        ids << "20261004120000-0a1b2c3d"

        expect { source.jobs }.to raise_error(Errno::ENOENT)
      end
    end

    it "never refreshes, writes, signals or logs" do
      start
      hand_record(pid: nil)
      before = record_files
      expect(runtime).not_to receive(:get_record)
      expect(Samagotchi::ProcessGroup).not_to receive(:signal)
      expect(Samagotchi::Log).not_to receive(:warn)

      source.jobs

      expect(record_files).to eq(before)
    end
  end

  describe "#stop" do
    it "stops an own task as the user and carries its record" do
      record = start

      expect(source.stop(record.id)).to have_attributes(outcome: :stopped,
                                                        record: have_attributes(status: "stopped", stop_reason: "stopped_by_user"))
      expect(source.jobs).to eq([])
    end

    it "refuses a task chi can't confirm is still its own: nothing is signalled or written" do
      live = start
      ids.clear
      # Its pid leads a group, but no start time says it is still chi's.
      unverified = hand_record(pid: live.pid)
      broken = hand_record(pid: live.pid)
      File.write("tmp/tasks/#{broken}/task.json", "{")
      before = record_files

      expect(source.stop(unverified)).to have_attributes(outcome: :not_verified, record: have_attributes(status: "running"))
      expect(source.stop(broken)).to have_attributes(outcome: :not_verified, record: nil)
      expect(record_files).to eq(before)
      expect(Samagotchi::ProcessGroup.leader?(live.pid)).to be(true)
    end

    it "keeps not found, already ended and an error apart" do
      other = start
      ids.clear
      ended = hand_record(pid: 1, status: "completed")
      failing = start

      expect(source.stop(other.id).outcome).to eq(:not_found)
      ids << "20261004120000-0a1b2c3d"
      expect(source.stop("20261004120000-0a1b2c3d").outcome).to eq(:not_found)
      expect(source.stop(ended)).to have_attributes(outcome: :not_running, record: have_attributes(status: "completed"))
      allow(runtime).to receive(:stop_task).with(failing.id, by: "user").and_return([nil, "Error: no"])
      expect(source.stop(failing.id)).to have_attributes(outcome: :failed, error: "Error: no")
      allow(runtime).to receive(:stop_task).and_call_original
    end
  end
end
