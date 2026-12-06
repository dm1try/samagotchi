# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "pathname"
require "securerandom"
require "shellwords"
require "time"
require_relative "../atomic_file"
require_relative "../git_env"
require_relative "../log"
require_relative "../process_group"
require_relative "../spawn_env"
require_relative "../task_files"
require_relative "../task_transcript"
require_relative "../tool_names"
require_relative "leftovers"
require_relative "shell"
require_relative "task_record"

module Samagotchi
  module Tools
    module TaskRuntime
      STOP_GRACE_SEC = 3.0
      STOP_POLL_INTERVAL_SEC = 0.1
      METADATA_VERSION = TaskRecord::METADATA_VERSION
      OUTPUT_TAIL_READ_BYTES = 16 * 1024
      # task_wait and task_get add it to a task the user stopped (the web's
      # stop-task button), so the model doesn't rerun the job.
      # A record whose pid isn't a process group chi started (missing, 0, 1,
      # not a number, or a pid another process reuses): nothing is signalled.
      NOT_CHIS_PROCESS = "the task's process is gone or isn't the one chi started"
      USER_STOP_NOTE = "note: the user stopped this task; don't restart it unless they ask."
      # What a shell leaves holding the task's log when it exits (`cmd &`
      # with no `wait`): the waiter of the chi that started it gives it
      # LEFTOVER_GRACE_SEC, then stops the group (TERM,
      # LEFTOVER_STOP_GRACE_SEC, KILL), as execute does (Leftovers). A
      # refresh that finds one no waiter here watches (that chi is gone)
      # stops it at once, with a shorter TERM grace and KILL wait: it blocks
      # that read. HELD_RECHECK_SEC: the refresh looks twice before it
      # signals, since two held? probes at once read each other as holders.
      LEFTOVER_GRACE_SEC = Leftovers::GRACE_SEC
      LEFTOVER_STOP_GRACE_SEC = 1.0
      SETTLE_ON_EXIT_SECONDS = LEFTOVER_GRACE_SEC + LEFTOVER_STOP_GRACE_SEC + ProcessGroup::KILL_WAIT_SEC + 0.5
      REFRESH_STOP_GRACE_SEC = 0.5
      REFRESH_KILL_WAIT_SEC = 0.5
      HELD_RECHECK_SEC = 0.05
      # Set on a waiter thread (record_exit_status) while it settles the
      # task's leftovers: a refresh in this process then only reads.
      SETTLING = :samagotchi_task_settling

      # This process's live waiters by task id (record_exit_status), and the
      # lock a waiter's last write and task_stop's flag take, so neither
      # writes over the other in this process.
      @waiters = {}
      @waiters_lock = Mutex.new
      @settle_lock = Mutex.new

      module_function

      # @param marker_env [Hash] chi's own variables, set over the model's +env+
      def create_task(command, cwd: nil, env: nil, marker_env: {})
        normalized_command = command.to_s.strip
        return [nil, "Error: command is required"] if normalized_command.empty?

        resolved_cwd = normalize_cwd(cwd)
        return [nil, "Error: cwd not found: #{resolved_cwd}"] unless Dir.exist?(resolved_cwd)

        spawn_env, env_error = SpawnEnv.spawn_env_for(env)
        return [nil, env_error] if env_error

        spawn_env = spawn_env.merge(marker_env || {})

        task_id = generate_task_id
        task_dir = TaskFiles.task_dir_for(task_id)
        output_path = File.join(task_dir, TaskFiles::OUTPUT_FILENAME)
        # Absolute: the trap writes it wherever the shell is when it exits
        # (a +cwd+, or a cd in the command). Ruby opens output_path here.
        exit_code_path = File.expand_path(File.join(task_dir, TaskFiles::EXIT_CODE_FILENAME))

        FileUtils.mkdir_p(task_dir)
        exclude_task_dir

        # The child writes to it; the ensure below closes the parent's copy.
        output_io = File.open(output_path, "a") # rubocop:disable Style/FileOpen
        output_io.sync = true
        # Shared across the spawn, as Execute.spawn_logged holds its logs:
        # the shell and every process it starts inherit it, so a holder left
        # when the shell exits shows (Leftovers.held?).
        output_io.flock(File::LOCK_SH)

        wrapped_command = wrapped_shell_command(normalized_command, exit_code_path)
        # Non-login, the shell Execute uses too (Shell).
        pid = ProcessGroup.spawn(
          spawn_env,
          *Shell.argv(wrapped_command),
          chdir: resolved_cwd,
          out: output_io,
          err: output_io
        )
        waiter = Process.detach(pid)
        # Read now, compared before each signal: a pid reused later is not this task.
        pid_started = ProcessGroup.start_time(pid)

        record = TaskRecord.running(id: task_id, command: normalized_command, cwd: resolved_cwd, pid: pid,
                                    pid_started: pid_started, started_at: timestamp,
                                    output_path: output_path, exit_code_path: exit_code_path)

        write_record(record)
        record_exit_status(waiter, exit_code_path, task_id: task_id)
        [record, nil]
      rescue StandardError => e
        [nil, "Error: #{e.message}"]
      ensure
        output_io&.close
      end

      # The shell's status from chi's waiter (+waiter+, a Process.detach
      # thread), for a shell whose EXIT trap wrote nothing: one killed by a
      # signal (zsh's sh mode skips the trap on TERM, INT and KILL) gets
      # 128 + the signal, one whose command replaced the trap gets its exit
      # status. Only while this chi runs. A record a refresh finished in
      # between (failed, no exit code) is corrected; a stopped task (its
      # stop flag on disk) is left as task_stop records it.
      # Then the task's leftovers (leftovers_after_exit): a process the
      # shell left holding the log gets the grace and is stopped, and the
      # record is finished in one write with its +leftovers+. While this
      # thread lives, it is the task's one settler in this process
      # (waiter_for): a refresh here leaves a held record running.
      # The thread is named EXIT_STATUS_THREAD (a spec joins them with
      # #quiesce! before it removes the tasks' folder) here, before it
      # returns: named from inside, a thread not yet scheduled was missed by
      # that join.
      # @return [Thread]
      def record_exit_status(waiter, path, task_id:)
        # Absolute now: safe against a later chdir.
        record_path = File.expand_path(TaskFiles.metadata_path(task_id))
        path = File.expand_path(path)
        started = record_at(record_path)
        logs = log_paths(started).map { |log| File.expand_path(log) }
        thread = Thread.new do
          Thread.current.report_on_exception = false
          code = status_code(waiter.value)
          next if code.nil? || record_at(record_path)&.stop_requested_by

          # Atomic (temp file + rename), as the shell's trap writes it
          # (wrapped_shell_command): a reader sees the whole code or no file,
          # never an empty one. The !File.exist? rule stands: the shell's
          # trap runs before this reap, so its code is not overwritten.
          AtomicFile.write(path, code.to_s) if !File.exist?(path) && Dir.exist?(File.dirname(path))
          found = leftovers_after_exit(record_path, logs, started&.pid)
          settle(record_path, read_exit_code(path) || code, found)
        rescue StandardError => e
          Log.debug(:turn, "task_exit_code_failed", id: task_id, error: e.class.name, msg: e.message)
        ensure
          forget_waiter(task_id, Thread.current)
        end
        thread.name = EXIT_STATUS_THREAD
        remember_waiter(task_id, thread, started&.pid, waiter)
        thread
      end

      # This process's waiter of +task_id+ while it lives, else nil (none
      # started here, done, killed, or a fork's copy of the table). With
      # +pid+, only a waiter of that pid (a record whose pid changed since
      # isn't the process it waits on).
      # @return [Thread, nil]
      def waiter_for(task_id, pid: nil)
        @waiters_lock.synchronize do
          thread, waited = @waiters[task_id]
          next (pid.nil? || pid == waited ? thread : nil) if thread&.alive?

          @waiters.delete(task_id)
          nil
        end
      end

      def remember_waiter(task_id, thread, pid, detach)
        @waiters_lock.synchronize { @waiters[task_id] = [thread, pid, detach] if thread.alive? }
      end

      def forget_waiter(task_id, thread)
        @waiters_lock.synchronize { @waiters.delete(task_id) if @waiters[task_id]&.first == thread }
      end

      # The waiter's look once the shell is reaped: a process still holding
      # +logs+ gets LEFTOVER_GRACE_SEC, then its group is stopped
      # (Leftovers.check), unless a task_stop flags the record first.
      # @return [Symbol, nil] :stopped, :detached, or nil (nothing held)
      # +pgid+ is the pid this waiter waited on (read as it started), never
      # the record's pid read now: an edited task.json can't steer a signal.
      def leftovers_after_exit(record_path, logs, pgid)
        return nil if logs.empty? || !ProcessGroup.signalable?(pgid)

        Thread.current[SETTLING] = true
        outcome = Leftovers.check(pgid, logs, grace: LEFTOVER_GRACE_SEC, stop_grace: LEFTOVER_STOP_GRACE_SEC,
                                              poll: Leftovers::POLL_SEC, deadline: nil,
                                              cancelled: -> { record_at(record_path)&.stop_requested_by })
        Thread.current[SETTLING] = false unless outcome.leftovers
        outcome.leftovers
      end

      # The waiter's one write: a record still running (held through the
      # grace) is finished with the shell's code and +found+; one a refresh
      # finished meanwhile is corrected. A stop's flag wins.
      def settle(record_path, code, found)
        @settle_lock.synchronize do
          record = record_at(record_path)
          next if record.nil? || record.stop_requested_by
          next correct_finished_record(record_path, code, leftovers: found) unless record.running?
          next unless found && code

          AtomicFile.write(record_path, record_json(finished_with(record, code).with(leftovers: found.to_s,
                                                                                     finished_at: timestamp)))
        end
      end

      # The task's logs as its record names them: output_path, and a
      # handed-over execute's stderr_path.
      def log_paths(record)
        return [] unless record

        # A relative log (create_task's output_path) is read under the
        # thread's root (TaskFiles.with_root); the record keeps it as is.
        [record.output_path, record.stderr_path].filter_map { |log| TaskFiles.rooted(log.to_s) unless log.to_s.empty? }
      end

      # The one line task_get, task_wait (and the finish note) and task_list
      # add for a record with +leftovers+; nil without.
      def leftovers_note(record)
        kind = record.leftovers.to_s.to_sym
        Leftovers::TASK_ADVICE.key?(kind) ? Leftovers.task_hint(kind) : nil
      end

      # A Process::Status as a shell reports one: its exit status, or
      # 128 + the signal that killed it.
      def status_code(status)
        return nil unless status

        status.exitstatus || (status.termsig && (128 + status.termsig))
      end

      # record_exit_status's threads' name.
      EXIT_STATUS_THREAD = "task_exit_status"

      # Join this process's already-reaped tasks, sharing one timeout. A
      # shell that exits after the snapshot is not included.
      # @return [Array<Thread>] the selected waiters still alive at the deadline
      def settle_pending!(timeout:)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        threads = @waiters_lock.synchronize do
          @waiters.values.filter_map do |thread, pid, detach|
            thread if thread != Thread.current && thread.alive? && shell_reaped?(thread, pid, detach)
          end
        end
        threads.each { |thread| thread.join([deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max) }
        alive = threads.select(&:alive?)
        Log.warn(:turn, "task_leftovers_unsettled", count: alive.size) unless alive.empty?
        alive
      end

      # Whether a waiter's shell is reaped: its detach thread ended, the
      # waiter is past the reap (SETTLING), or the pid is gone. Right after
      # Process.detach reaps the shell its thread still runs a moment and
      # SETTLING isn't set yet; kill(0) reads ESRCH only after the reap
      # (a zombie answers), and a reused pid reads alive and is skipped.
      def shell_reaped?(thread, pid, detach)
        !detach.alive? || thread[SETTLING] || (ProcessGroup.signalable?(pid) && !ProcessGroup.alive?(pid))
      end

      # Joins every live EXIT_STATUS_THREAD, for up to +timeout+ s in all: a
      # spec calls it (with_task_dir) after stopping its tasks and before it
      # removes their folder, which a recorder may still write into. chi
      # itself doesn't call it.
      # @return [Array<Thread>] the ones still alive after +timeout+ (empty
      #   when quiet)
      def quiesce!(timeout: 5)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        threads = Thread.list.select { |thread| thread.name == EXIT_STATUS_THREAD && thread != Thread.current }
        threads.each { |thread| thread.join([deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max) }
        threads.select(&:alive?)
      end

      # Reasons a refresh finishes a record with when it read no exit code.
      MISSING_CODE_REASONS = ["process_ended_without_exit_code", NOT_CHIS_PROCESS].freeze

      # A record a refresh finished before the exit code was there (failed,
      # exit_code nil, no stop) gets +code+; finished_at is kept. With
      # +leftovers+, a finished record without the key gets it too.
      def correct_finished_record(record_path, code, leftovers: nil)
        record = record_at(record_path)
        return unless record && !record.running? && !record.stop_requested_by

        updates = {}
        if code && record.exit_code.nil? && MISSING_CODE_REASONS.include?(record.stop_reason)
          updates.merge!(status: code.zero? ? "completed" : "failed", exit_code: code, stop_reason: nil)
        end
        updates[:leftovers] = leftovers.to_s if leftovers && record.leftovers.nil?
        return if updates.empty?

        AtomicFile.write(record_path, record_json(record.with(**updates)))
      end

      def record_at(path)
        return nil unless File.file?(path)

        TaskRecord.from_file(JSON.parse(File.read(path)))
      rescue JSON::ParserError
        nil
      end

      # A record for a command chi already runs: an execute still running at
      # its limit, handed over as a task (ToolNames::Execute::HANDED_OVER), given as a
      # TaskRecord.running whose +started_at+ is the spawn's. Its logs and
      # exit_code file stay where execute put them, so the paths must be
      # absolute; +stderr_path+ is a log of its own (task_wait tails it).
      # The pid's start time is read here, at the hand-over, not at the
      # spawn (a quick execute is spared the ps): read while execute's
      # detach waiter is still running, so the pid is still its child.
      # @param task [TaskRecord]
      # @return [Array(TaskRecord, nil), Array(nil, String)] the record, or an error
      def adopt(task)
        id = task.id
        return [nil, "Error: invalid task id: #{id}"] unless TASK_ID_SHAPE.match?(id.to_s)
        return [nil, "Error: task already exists: #{id}"] if File.exist?(TaskFiles.metadata_path(id))

        relative = %i[output_path stderr_path exit_code_path].find { |key| !File.absolute_path?(task.public_send(key).to_s) }
        return [nil, "Error: #{relative} must be absolute: #{task.public_send(relative)}"] if relative

        pid = task.pid
        return [nil, "Error: not a process chi can stop: #{pid.inspect}"] unless ProcessGroup.signalable?(pid)

        cwd = task.cwd
        record = task.with(command: task.command.to_s.strip, cwd: File.expand_path(cwd.to_s.empty? ? Dir.pwd : cwd),
                           pid_started: ProcessGroup.start_time(pid), handed_over_by: ToolNames::Execute::NAME)
        write_record(record)
        exclude_task_dir
        [record, nil]
      rescue StandardError => e
        [nil, "Error: #{e.message}"]
      end

      def list_records
        ensure_tasks_dir
        task_dirs = Dir.glob(File.join(TaskFiles.tasks_dir, "*"))
                       .select { |path| File.directory?(path) }

        task_dirs.map do |task_dir|
          id = File.basename(task_dir)
          record = load_record(id)
          next nil unless record

          refresh_record(record)
        end.compact.sort_by { |record| record.created_at.to_s }.reverse
      end

      # The tasks this conversation started that are still running: its
      # task_create calls and the executes it handed over at their limit.
      # Only those results count: records are shared by every session in the
      # worker's cwd, and task_list shows them all.
      # TaskTranscript.created_ids_in reads which.
      # @return [Array<Hash>] {id:, command:}, oldest first
      def running_created_in(messages)
        TaskTranscript.created_ids_in(messages).filter_map do |id|
          record, _error = get_record(id)
          { id: id, command: record.command.to_s } if record&.running?
        end
      end

      def get_record(task_id)
        record = load_record(task_id)
        return [nil, not_found(task_id)] unless record

        [refresh_record(record), nil]
      rescue StandardError => e
        [nil, "Error: #{e.message}"]
      end

      def output_tail_lines(path, line_count)
        return "" unless File.file?(path)

        size = File.size(path)
        offset = [size - OUTPUT_TAIL_READ_BYTES, 0].max
        content = File.open(path, "rb") do |file|
          file.seek(offset)
          file.read
        end
        # Read binary: relabel as UTF-8 and scrub before the split (which
        # raises on invalid bytes). The seek can land mid-character and a log
        # can hold real binary bytes; a BINARY tail raises
        # Encoding::CompatibilityError once joined with UTF-8 text (a task
        # finish wake's note, task_wait's response, execute's hand-over).
        content = content.force_encoding(Encoding::UTF_8).scrub
        content = content.split("\n", 2).last.to_s if offset.positive?
        content.lines.last(line_count).join
      end

      # A requested stop ends as "stopped" whatever the exit code: the flag
      # is on disk before the TERM, so a reader refreshing the record while
      # the group dies records the stop, not a failure.
      # @param by [String] "model" (task_stop) or "user" (the web's button)
      def stop_task(task_id, by:)
        record = load_record(task_id)
        return [nil, not_found(task_id)] unless record

        refreshed = refresh_record(record)
        return [refreshed, nil] unless refreshed.running?

        # Checked again just before the signal: never a group chi didn't
        # start. A shell already gone whose leftovers still hold the log
        # (a waiter's grace) is stopped by its group.
        leftover = !chis_group?(refreshed, started: refreshed.pid_started)
        return [mark_not_chis(refreshed), nil] if leftover && !leftover_group?(refreshed)

        flagged = @settle_lock.synchronize do
          current = current_record(refreshed)
          next current unless current.running?

          current.with(stop_requested_by: by.to_s).tap { |with_flag| write_record(with_flag) }
        end
        return [flagged, nil] unless flagged.running?

        if leftover
          Leftovers.stop_group(flagged.pid, log_paths(flagged), grace: STOP_GRACE_SEC, poll: STOP_POLL_INTERVAL_SEC)
        else
          # A group that isn't ours (EPERM) is an error, not a stop.
          ProcessGroup.stop(flagged.pid, grace: STOP_GRACE_SEC, poll: STOP_POLL_INTERVAL_SEC, quiet: [Errno::ESRCH])
        end

        updated = mark_stopped(refresh_record(flagged))
        write_record(updated)

        [updated, nil]
      rescue StandardError => e
        [nil, "Error: #{e.message}"]
      end

      # A running record whose shell is dead and reaped while processes of
      # its group still hold its logs: the group is the task's (a pgid isn't
      # reused while it has members).
      def leftover_group?(record)
        pid = record.pid
        ProcessGroup.signalable?(pid) && (waiter_for(record.id, pid: pid) || !ProcessGroup.alive?(pid)) &&
          ProcessGroup.group_alive?(pid) &&
          Leftovers.held?(log_paths(record))
      end

      def refresh_record(record)
        return record unless record.running?

        pid = record.pid
        return record if chis_group?(record, started: record.pid_started)

        # This process's waiter of this pid not done yet: the pid was its
        # shell. A zombie keeps the pid until the waiter reaps it; after
        # that (the waiter's grace) the pid can't be reused while the group
        # still has members (POSIX), and with the group empty a reused pid
        # is only read here: every signal below first checks the group.
        waiter = waiter_for(record.id, pid: pid)
        return mark_not_chis(record) unless ProcessGroup.signalable?(pid) && (waiter || !ProcessGroup.alive?(pid))

        # Gone: its exit code says how it ended, once nothing it left holds
        # the log. This process's waiter settles a held one (a refresh only
        # reads it); with none here, the refresh does.
        logs = log_paths(record)
        return current_record(record) if waiter && (waiter[SETTLING] || Leftovers.held?(logs))
        return settle_from_refresh(record, logs) if !waiter && Leftovers.held?(logs)

        mark_finished_without_exit_code(record)
      end

      # A record whose shell is gone, its log still held, and no waiter here
      # (the chi that started it is gone, or another process reads): a
      # second look after HELD_RECHECK_SEC, then the group is stopped
      # without the waiter's grace (the shell may be long gone) and the
      # record finished with what was found. A group already empty at the
      # first look is never signalled: a log still held then is a holder
      # outside it (detached). Blocks this read up to
      # REFRESH_STOP_GRACE_SEC + REFRESH_KILL_WAIT_SEC and a ps.
      def settle_from_refresh(record, logs)
        return mark_finished_without_exit_code(record) if current_record(record).stop_requested_by

        group = ProcessGroup.group_alive?(record.pid)
        sleep(HELD_RECHECK_SEC)
        return mark_finished_without_exit_code(record) unless Leftovers.held?(logs)

        found = if group
                  Leftovers.stop_group(record.pid, logs, grace: REFRESH_STOP_GRACE_SEC, poll: Leftovers::POLL_SEC,
                                                         kill_wait: REFRESH_KILL_WAIT_SEC)
                else
                  :detached
                end
        mark_finished_without_exit_code(record, leftovers: found)
      end

      # Whether the record's pid still leads its own group. With +started+
      # (the start time recorded at task_create), also the same process: a
      # ps per call on macOS (~5 ms), asked by each refresh (task_list,
      # task_get, each task_wait poll) so a reused pid reads as exited, and
      # by task_stop again just before the signal.
      def chis_group?(record, started: nil) = ProcessGroup.leader?(record.pid, started: started)

      # A running record whose pid isn't a group chi started (NOT_CHIS_PROCESS)
      # ends as failed, unless its exit code or a stop on disk says more.
      def mark_not_chis(record)
        mark_finished_without_exit_code(record, missing_reason: NOT_CHIS_PROCESS)
      end

      # A session id (a uuid) is never a task's: task ids are a timestamp
      # and hex (20261005093000-1a2b3c4d).
      SESSION_ID_SHAPE = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

      # A model mixing up ids (Qwen passes session ids to task_get and
      # task_stop) is told which kind it passed and where task ids come from.
      def not_found(task_id)
        error = "Error: task not found: #{task_id}"
        return error unless SESSION_ID_SHAPE.match?(task_id.to_s)

        "#{error} (that is a session id; task ids come from task_create, and task_list lists them)"
      end

      # Exactly the shape generate_task_id makes. Anything else (../x, an
      # absolute path) is no task, so a model's id never leaves tmp/tasks.
      TASK_ID_SHAPE = /\A\d{14}-\h{8}\z/

      def load_record(task_id)
        return nil unless TASK_ID_SHAPE.match?(task_id.to_s)

        path = TaskFiles.metadata_path(task_id)
        return nil unless File.exist?(path)

        TaskRecord.from_file(JSON.parse(File.read(path)))
      rescue JSON::ParserError
        nil
      end

      def write_record(record)
        ensure_tasks_dir
        dir = TaskFiles.task_dir_for(record.id)
        FileUtils.mkdir_p(dir)

        path = File.join(dir, TaskFiles::METADATA_FILENAME)
        AtomicFile.write(path, record_json(record))
      end

      def record_json(record) = JSON.pretty_generate(record.to_file) + "\n"

      def ensure_tasks_dir
        FileUtils.mkdir_p(TaskFiles.tasks_dir)
      end

      def exclude_task_dir
        dir = File.realpath(TaskFiles.root || Dir.pwd)
        out, err, status = Open3.capture3(GitEnv::UNSET, "git", "-C", dir, "rev-parse",
                                          "--show-toplevel", "--git-common-dir")
        unless status.success?
          Log.warn(:turn, "task_exclude_failed", msg: err.strip) unless err.include?("not a git repository")
          return
        end

        root, common = out.lines.map(&:chomp)
        relative = Pathname.new(dir).relative_path_from(Pathname.new(File.realpath(root))).to_s
        path = relative == "." ? TaskFiles::TASKS_DIR : File.join(relative, TaskFiles::TASKS_DIR)
        raise ArgumentError, "task path contains a newline" if path.match?(/[\r\n]/)

        pattern = "/#{path.gsub(/([\\*?\[\]])/, '\\\\\1')}/"
        exclude = File.join(File.expand_path(common, dir), "info", "exclude")
        FileUtils.mkdir_p(File.dirname(exclude))
        File.open(exclude, File::RDWR | File::CREAT, 0o666) do |file|
          file.flock(File::LOCK_EX)
          contents = file.read
          next if contents.lines.any? { |line| line.chomp == pattern }

          file.write("\n") unless contents.empty? || contents.end_with?("\n")
          file.write("#{pattern}\n")
        end
      rescue StandardError => e
        Log.warn(:turn, "task_exclude_failed", error: e.class.name, msg: e.message)
      end

      def generate_task_id
        loop do
          candidate = "#{Time.now.utc.strftime("%Y%m%d%H%M%S")}-#{SecureRandom.hex(4)}"
          return candidate unless File.exist?(TaskFiles.metadata_path(candidate))
        end
      end

      def normalize_cwd(cwd)
        value = cwd.to_s.strip
        value.empty? ? Dir.pwd : File.expand_path(value)
      end

      # The command with an EXIT trap set before it that writes the shell's
      # exit status to +exit_code_path+. A prefix, not lines after the
      # command: a trailing "\\" or "|" in the command would swallow those,
      # and an `exit N` or a `set -e` failure would skip them. A command that
      # sets its own EXIT trap replaces this one, and a shell killed by a
      # signal skips it (zsh's sh mode, on TERM, INT and KILL): no exit_code
      # file from the shell then. The waiter of the chi that started it
      # writes the code instead (record_exit_status: the status, or
      # 128 + the signal); with that chi gone too, the task ends failed with
      # process_ended_without_exit_code.
      #
      # Written atomically: to a "<exit_code_path>.tmp" beside it, then
      # `mv`'d (a rename) onto the path, so a reader sees the whole code or
      # no file, never an empty one (an in-place write can be read between
      # its create and its write; record_exit_status writes the same way).
      # A shell killed between the two leaves the .tmp behind: nothing lists
      # the files of a task dir (task_list lists its dirs, records name
      # their files), so it is invisible.
      def wrapped_shell_command(command, exit_code_path)
        tmp = "#{exit_code_path}.tmp"
        write = %(printf "%s" "$?" > #{Shellwords.escape(tmp)} && mv -f #{Shellwords.escape(tmp)} #{Shellwords.escape(exit_code_path)})
        "trap #{Shellwords.escape(write)} EXIT\n#{command}\n"
      end

      # @param leftovers [Symbol, nil] what a refresh found left holding the log
      def mark_finished_without_exit_code(record, missing_reason: "process_ended_without_exit_code", leftovers: nil)
        record = current_record(record)
        return record unless record.running?

        exit_code = read_exit_code(record.exit_code_path)
        record =
          if record.stop_requested_by
            mark_stopped(record.with(exit_code: exit_code))
          elsif exit_code.nil?
            record.with(status: "failed", exit_code: nil, stop_reason: record.stop_reason || missing_reason)
          else
            finished_with(record, exit_code)
          end
        record = record.with(leftovers: leftovers.to_s) if leftovers && !record.stop_requested_by
        record = record.with(finished_at: record.finished_at || timestamp)
        write_record(record)
        record
      end

      # +record+ ended with the shell's +code+: completed on 0, else failed.
      def finished_with(record, code)
        code.zero? ? record.with(status: "completed", exit_code: 0) : record.with(status: "failed", exit_code: code)
      end

      # The disk copy when it is newer than +record+: already finished, or
      # flagged by a stop that started after +record+ was read.
      def current_record(record)
        disk = load_record(record.id)
        return record unless disk
        return disk if !disk.running? || disk.stop_requested_by

        record
      end

      def mark_stopped(record)
        record.with(status: "stopped", stop_reason: "stopped_by_#{record.stop_requested_by}",
                    finished_at: record.finished_at || timestamp)
      end

      # The code the shell's trap or the waiter wrote, or nil: no file yet,
      # or one an older chi's in-place write left empty. nil means "not
      # written", never a code: a refresh finishes the record as
      # process_ended_without_exit_code (and this process's waiter corrects
      # it when the code lands), the waiter's settle falls back to its own
      # status. Both writers now write by rename, so an empty file is only
      # ever one an older chi left behind.
      def read_exit_code(path)
        return nil if path.to_s.empty? || !File.exist?(path)

        content = File.read(path).strip
        return nil if content.empty?

        Integer(content, exception: false)
      rescue StandardError => _e
        nil
      end

      def timestamp
        Time.now.utc.iso8601
      end

      # No caller outside this file. A function a spec calls by name stays
      # public (refresh_record, waiter_for, load_record,
      # write_record, quiesce!…): no spec sends a private one.
      private_class_method :remember_waiter, :forget_waiter, :leftovers_after_exit, :settle, :log_paths,
                           :status_code, :correct_finished_record, :record_at,
                           :leftover_group?, :settle_from_refresh, :chis_group?, :mark_not_chis, :not_found,
                           :record_json, :ensure_tasks_dir, :normalize_cwd, :mark_finished_without_exit_code, :finished_with, :current_record,
                           :mark_stopped, :read_exit_code, :timestamp, :shell_reaped?
    end
  end
end
