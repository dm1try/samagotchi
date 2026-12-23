# frozen_string_literal: true

require "spec_helper"
require "samagotchi/session_manager"
require "samagotchi/tools/task_runtime"
require "support/task_dirs"

RSpec.describe Samagotchi::SessionManager::RunningTasks do
  include TaskDirs

  let(:runtime) { Samagotchi::Tools::TaskRuntime }

  around { |example| with_task_dir { |root| @root = root and example.run } }

  def read(id) = described_class.read_task(id, root: @root)

  # Every file under the folder, with its content and time.
  def files
    Dir.glob(File.join(@root, "**", "*")).select { |path| File.file?(path) }.to_h { |path| [path, [File.read(path), File.mtime(path)]] }
  end

  def hand_record(**fields)
    id = runtime.generate_task_id
    data = { "id" => id, "command" => "sleep 40", "status" => "running", "pid_started" => nil }.merge(fields.transform_keys(&:to_s))
    runtime.write_record(Samagotchi::Tools::TaskRecord.from_file(data))
    id
  end

  describe ".read_task" do
    it "gives a running task's kind and its record" do
      record, = runtime.create_task("sleep 30")

      expect(read(record.id)).to have_attributes(kind: :running, error: nil,
                                                 record: have_attributes(id: record.id, command: "sleep 30", pid: record.pid))
    end

    it "calls a live pid with no start time unverified, its record there" do
      record, = runtime.create_task("sleep 30")
      id = hand_record(pid: record.pid)

      expect(read(id)).to have_attributes(kind: :unverified, record: have_attributes(id: id))
    end

    it "gives nil for an ended task, one whose pid is another process's or gone, an unknown id and no id at all" do
      record, = runtime.create_task("sleep 30")
      ended = hand_record(pid: record.pid, status: "completed")
      reused = hand_record(pid: record.pid, pid_started: "another start")
      no_pid = hand_record(pid: nil)

      expect([ended, reused, no_pid, "20261004120000-0a1b2c3d", "../x"].map { |id| read(id) }).to all(be_nil)
    end

    it "calls a record that doesn't read unreadable, with its error and no record, and logs nothing" do
      id = hand_record(pid: 1)
      File.write(File.join(@root, "tmp/tasks", id, "task.json"), "{")
      expect(Samagotchi::Log).not_to receive(:warn)

      expect(read(id)).to have_attributes(kind: :unreadable, record: nil, error: JSON::ParserError)
    end

    # TaskRuntime.get_record settles such a record: a read by a list must not.
    it "never writes, not even for a record marked running whose process is gone" do
      gone = hand_record(pid: nil)
      record, = runtime.create_task("sleep 30")
      before = files

      [gone, record.id].each { |id| read(id) }

      expect(files).to eq(before)
    end
  end

  describe ".of" do
    it "lists what read_task finds as before: an unreadable one with no command, and one warning naming it" do
      state_dir = Dir.mktmpdir
      record, = runtime.create_task("sleep 30")
      broken = hand_record(pid: 1)
      File.write(File.join(@root, "tmp/tasks", broken, "task.json"), "[]")
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: @root)
      session.messages.concat([record.id, broken].map { |id| { role: "tool_response", content: "[task_create]\ntask_id: #{id}" } })
      session.save(state_dir: state_dir)
      expect(Samagotchi::Log).to receive(:warn).once
        .with(:worker, "session_task_check_failed", sid: session.id, task_id: broken, error: "JSON::ParserError")

      listing = described_class.of([session.id], state_dir: state_dir)

      expect(listing.running.map(&:to_wire)).to eq([{ "session_id" => session.id, "id" => record.id, "command" => "sleep 30" }])
      expect(listing.unreadable.map(&:to_wire)).to eq([{ "session_id" => session.id, "id" => broken, "command" => nil }])
    end

    # So a delete or an archive names it and asks, and retention stops it.
    it "lists the user's own ! line that became a task" do
      state_dir = Dir.mktmpdir
      record, = runtime.create_task("sleep 30")
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: @root)
      session.messages << { role: "user", content: "!(sleep 30)\nmoved", task_id: record.id }
      session.save(state_dir: state_dir)

      expect(described_class.of([session.id], state_dir: state_dir).running.map(&:id)).to eq([record.id])
    end
  end
end
