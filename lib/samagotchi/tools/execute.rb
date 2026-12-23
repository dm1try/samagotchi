# frozen_string_literal: true

require "fileutils"
require_relative "../config"
require_relative "../log"
require_relative "../paths"
require_relative "../process_group"
require_relative "leftovers"
require_relative "output_guardrails"
require_relative "shell"
require_relative "../spawn_env"
require_relative "../task_files"
require_relative "task_runtime"
require_relative "../tool_names"

module Samagotchi
  module Tools
    # Runs an arbitrary shell command and returns stdout, stderr, and exit code.
    # The model can use this to execute Ruby snippets, run RSpec, or any other
    # shell command needed during code assistance via the memory-reliant harness.
    #
    # Examples the model can emit:
    #   <tool name="execute">ruby -e 'puts 2 + 2'</tool>
    #   <tool name="execute">bundle exec rspec spec/some_spec.rb --no-color</tool>
    #   <tool name="execute">ruby path/to/script.rb</tool>
    class Execute
      NAME        = ToolNames::Execute::NAME
      TIMEOUT_SEC = 120
      STOP_GRACE_SEC = 1.0
      STOP_POLL_INTERVAL_SEC = 0.05
      WAIT_SLICE_SEC = 0.2
      # What a stopped turn's command returns (ToolNames::Execute says which
      # stop each is for). slow-commands looks them up here by reflection.
      NOT_RUN_ON_STOP = ToolNames::Execute::NOT_RUN_ON_STOP
      STOPPED_BY_USER = ToolNames::Execute::STOPPED_BY_USER
      NOT_RUN_ON_SIGNAL = ToolNames::Execute::NOT_RUN_ON_SIGNAL
      STOPPED_BY_SIGNAL = ToolNames::Execute::STOPPED_BY_SIGNAL
      NOT_RUN_ON_SESSION_STOP = ToolNames::Execute::NOT_RUN_ON_SESSION_STOP
      STOPPED_BY_SESSION_STOP = ToolNames::Execute::STOPPED_BY_SESSION_STOP
      NOT_RUN_ON_COMMAND_STOP = ToolNames::Execute::NOT_RUN_ON_COMMAND_STOP
      # The first words of a command killed at the limit in kill mode (hooks
      # match on it).
      TIMEOUT_PREFIX = "Error: command timed out after"
      # How long the output may stay open once the shell has exited: a
      # `server &` child keeps the logs (Leftovers).
      BACKGROUND_GRACE_SEC = Leftovers::GRACE_SEC
      BACKGROUND_HINT = Leftovers.execute_hint(:stopped)
      # It had left the process group (setsid), so it is still running.
      BACKGROUND_DETACHED_HINT = Leftovers.execute_hint(:detached)
      # What a command still running at the limit gets (execute.on_timeout):
      # :task hands it over as a task (HANDED_OVER), :kill stops it.
      ON_TIMEOUT = %i[task kill].freeze
      # How many of the last lines of each log a hand-over shows.
      HAND_OVER_TAIL_LINES = 10
      # Where each command's logs and exit_code file live while it runs, and
      # after, for a handed-over one: <state dir>/execute/<id>/ (outside the
      # workspace, so git and `rm -rf tmp` never see them).
      LOGS_DIRNAME = "execute"
      STDOUT_LOG = "stdout.log"
      STDERR_LOG = "stderr.log"
      # A handed-over command's dir names its task.json here (the sweep).
      BACK_POINTER = "task"
      # The sweep (sweep_leftovers): a dir no command holds any more, with
      # no back-pointer after a day (chi died mid-execute), or whose task
      # record is gone or is older than RETENTION_DAYS.
      ORPHAN_AGE_SEC = 24 * 3600
      RETENTION_DAYS = 14
      # The first words of a command handed over as a task, and what follows
      # them on that line as regexp source (ToolNames::Execute says more).
      HANDED_OVER = ToolNames::Execute::HANDED_OVER
      HANDED_OVER_AFTER = ToolNames::Execute::HANDED_OVER_AFTER
      # A message from the user waiting for the turn hands a command over
      # early, but never before it has run this long: a short command ends
      # on its own first, and its result is the better answer.
      EARLY_HAND_OVER_FLOOR_SEC = 3

      def self.name        = NAME

      # A hand-over result's first line; its "task_id: …" line follows it.
      def self.handed_over_line(limit_sec)
        "#{HANDED_OVER} #{Integer(limit_sec)}s limit: moved to a background task, not killed."
      end

      # A hand-over result's first line when a message from the user is
      # waiting (the command ran +elapsed_sec+ seconds); its "task_id: …"
      # line follows it.
      def self.early_handed_over_line(elapsed_sec)
        "#{HANDED_OVER} #{Integer(elapsed_sec)}s mark: a message from the user is waiting, " \
          "so the command moved to a background task, not killed."
      end

      # @param cancelled [#call] true once the user stopped the turn: the
      #   command is killed (or not started) and its output so far returned
      # @param stop_reason [#call] the stop's reason (:signal: a signal to
      #   chi, :session_stopped: a session stop, which the result then names
      #   instead of the user)
      # @param env [Hash, nil] added to the command's environment, over
      #   chi's Ruby/Bundler variables scrubbed as task_create scrubs them
      #   (SpawnEnv.sanitized_spawn_env); chi's callers build it, so it
      #   may set those keys (task_create refuses them from the model)
      # @param on_timeout [Symbol, String, nil] :task or :kill (ON_TIMEOUT);
      #   nil reads execute.on_timeout
      # @param message_waiting [#call] true once a person's message waits for
      #   the turn's next step (Engine#input_waiting?): in :task mode, after
      #   EARLY_HAND_OVER_FLOOR_SEC, the command is handed over as a task at
      #   once, not at the limit. Never read in :kill mode, which never
      #   hands a command over.
      # @param handed_over_by [String] the record's, once it is a task
      #   (TaskRecord::BY_SHELL: the user's `!` line)
      # @param hand_over_note [String, nil] the hand-over's third line, for
      #   one no model waits for; "" for none, nil for #hand_over_words
      def self.call(command, cwd: nil, cancelled: -> { false }, stop_reason: -> {}, env: nil, on_timeout: nil,
                    message_waiting: -> { false }, declared_names: nil, handed_over_by: NAME, hand_over_note: nil)
        return not_run(stop_reason) if cancelled.call

        command = command.strip
        resolved_cwd = resolve_cwd(cwd)
        return "Error: cwd not found: #{resolved_cwd}" unless resolved_cwd

        sweep_leftovers_once
        timeout_sec = timeout_seconds
        stdout, stderr, status, held_open = run_command(command, timeout_sec: timeout_sec, cwd: resolved_cwd, cancelled: cancelled,
                                                                 env: env, on_timeout: on_timeout_mode(on_timeout),
                                                                 message_waiting: message_waiting,
                                                                 declared_names: declared_names,
                                                                 handed_over_by: handed_over_by, hand_over_note: hand_over_note)

        stdout_block = output_block("stdout", stdout)
        stderr_block = output_block("stderr", stderr)
        telemetry = telemetry_lines_for([stdout_block, stderr_block].join("\n"))

        parts = []
        parts.concat(telemetry) unless telemetry.empty?
        parts << stdout_block unless stdout_block.nil?
        parts << stderr_block unless stderr_block.nil?
        # "(no output)" says nothing matched: a bare "exit: 0" reads to a
        # model as "done, something happened".
        silent = stdout_block.nil? && stderr_block.nil?
        parts << (silent ? "exit: #{status.exitstatus} (no output)" : "exit: #{status.exitstatus}")
        parts << (held_open == :detached ? BACKGROUND_DETACHED_HINT : BACKGROUND_HINT) if held_open
        parts.join("\n")
      rescue HandedOver => e
        e.text
      rescue CommandTimedOut => e
        # Keep the "Error:" first line (callers classify on it), say how to run
        # a long command, and return whatever it printed before it was killed.
        stopped_result("#{TIMEOUT_PREFIX} #{timeout_sec}s\n#{timeout_hint(declared_names)}", e)
      rescue CommandCancelled => e
        first = STOPPED_BY.fetch(stop_reason.call, STOPPED_BY_USER)
        stopped_result("#{first} after #{e.elapsed.round}s (killed; rerun it if still needed)", e)
      rescue StandardError => e
        "Error: #{e.message}"
      end

      # What a command the turn's stop kept from starting returns.
      def self.not_run(stop_reason) = NOT_RUN.fetch(stop_reason.call, NOT_RUN_ON_STOP)

      # The texts above by the stop's reason; any other is the user's Stop.
      NOT_RUN = ToolNames::Execute::NOT_RUN
      STOPPED_BY = ToolNames::Execute::STOPPED_BY

      # execute.on_timeout, or the caller's: :task (the default) or :kill.
      def self.on_timeout_mode(value)
        value = Samagotchi::Config.get("execute.on_timeout") if value.nil? || value.to_s.strip.empty?
        mode = value.to_s.strip.downcase.to_sym
        ON_TIMEOUT.include?(mode) ? mode : :task
      end
      private_class_method :on_timeout_mode

      def self.stopped_result(first_line, error)
        parts = [first_line]
        parts << output_block("stdout", error.stdout)
        parts << output_block("stderr", error.stderr)
        parts.compact.join("\n")
      end
      private_class_method :stopped_result

      # The command's stdout and stderr go to two logs in its dir under the
      # state dir (logs_root), not to pipes: a command handed over at the
      # limit keeps writing there after execute (or chi) is gone. chi holds
      # each log with a shared flock across the spawn, so the command's
      # processes inherit open files a fresh exclusive flock can't get while
      # any of them still has one (held?). stdin is /dev/null: a background
      # group reading the terminal would stop on SIGTTIN. The shell is
      # detached at once; the waiter it returns reaps it, also after a
      # hand-over, so it never stays a zombie.
      def self.run_command(command, timeout_sec:, cwd:, cancelled: -> { false }, env: nil, on_timeout: :task,
                           message_waiting: -> { false }, declared_names: nil, handed_over_by: NAME, hand_over_note: nil)
        status = nil
        timed_out = false
        was_cancelled = false
        aborted = false
        handed_over = false
        early_tried = false
        held_open = false
        started_at = Time.now
        started = monotonic_time
        deadline = started + timeout_sec

        id = TaskRuntime.generate_task_id
        dir = File.join(logs_root, id)
        FileUtils.mkdir_p(dir)
        logs = [File.join(dir, STDOUT_LOG), File.join(dir, STDERR_LOG)]
        exit_code_path = File.join(dir, TaskFiles::EXIT_CODE_FILENAME)
        begin
          pid = spawn_logged(command, env: env, cwd: cwd, logs: logs, exit_code_path: exit_code_path)
        rescue StandardError => e
          Log.info(:turn, "execute_spawn_failed", id: id, error: e.class.name)
          FileUtils.rm_rf(dir)
          raise
        end
        # Never the command line or its output: a command may carry a
        # secret, and its output is the tool result's.
        Log.debug(:turn, "execute_started", id: id, pid: pid, timeout_sec: timeout_sec, on_timeout: on_timeout)
        wait_thr = Process.detach(pid)
        # A stop is done once the shell is reaped and nothing holds the logs:
        # a child that ignores TERM keeps them, so the stop goes on to KILL.
        stopped = -> { !wait_thr.alive? && !held?(logs) }

        begin
          until wait_thr.join(WAIT_SLICE_SEC)
            if cancelled.call
              was_cancelled = true
              break
            elsif monotonic_time > deadline
              timed_out = true
              break
            elsif !early_tried && on_timeout == :task && monotonic_time - started >= EARLY_HAND_OVER_FLOOR_SEC &&
                  message_waiting.call
              # One try: a command that can't be adopted goes on to its limit.
              early_tried = true
              task = TaskRecord.running(id: id, command: command, cwd: cwd, pid: pid, started_at: started_at.utc.iso8601,
                                        output_path: logs[0], stderr_path: logs[1], exit_code_path: exit_code_path,
                                        handed_over_by: handed_over_by)
              text = hand_over(task, waiter: wait_thr, timeout_sec: timeout_sec, dir: dir,
                                     early_sec: monotonic_time - started, declared_names: declared_names,
                                     note: hand_over_note)
              if text
                handed_over = true
                Log.info(:turn, "execute_handed_over", id: id, after_sec: (monotonic_time - started).round, early: true)
                raise HandedOver, text
              end
            end
          end
          # Ended right at the deadline: finished, not timed out.
          timed_out = false if timed_out && !wait_thr.alive?
          if timed_out && on_timeout == :task
            task = TaskRecord.running(id: id, command: command, cwd: cwd, pid: pid, started_at: started_at.utc.iso8601,
                                      output_path: logs[0], stderr_path: logs[1], exit_code_path: exit_code_path,
                                      handed_over_by: handed_over_by)
            text = hand_over(task, waiter: wait_thr, timeout_sec: timeout_sec, dir: dir, declared_names: declared_names,
                                   note: hand_over_note)
            if text
              handed_over = true
              Log.info(:turn, "execute_handed_over", id: id, after_sec: timeout_sec)
              raise HandedOver, text
            end
            # Not adopted because it ended meanwhile: finished too.
            timed_out = false unless wait_thr.alive?
          end
          terminate_process_tree(pid, stopped: stopped) if timed_out || was_cancelled
          wait_thr.join
          status = wait_thr.value
        rescue HandedOver
          raise
        rescue Exception => e # rubocop:disable Lint/RescueException -- kill the child, then re-raise
          # An Interrupt (or anything else) mid-wait: the child is in its own
          # process group, so it never saw the SIGINT. Kill it.
          aborted = true
          Log.info(:turn, "execute_aborted", id: id, error: e.class.name)
          terminate_process_tree(pid, stopped: stopped) if wait_thr.alive?
          raise
        ensure
          unless handed_over
            # The shell is gone; a child it put in the background may still
            # hold the logs. Already stopped (timeout, Stop, an exception): no
            # more checks.
            unless timed_out || was_cancelled || aborted
              outcome, held_open = background_check(pid, logs, deadline: deadline, cancelled: cancelled)
              was_cancelled = true if outcome == :cancelled
              # Under on_timeout: task too: the shell is reaped, there is no
              # leader left to hand over.
              timed_out = true if outcome == :timeout
            end
            stdout_text, stderr_text = logs.map { |path| read_log(path) }
            # A holder left running (setsid) still writes there: the dir
            # stays, and the sweep removes it once no one holds the logs.
            FileUtils.rm_rf(dir) unless held_open == :detached
          end
        end

        elapsed_ms = ((monotonic_time - started) * 1000).round
        if timed_out
          Log.info(:turn, "execute_timed_out", id: id, after_sec: timeout_sec)
          raise CommandTimedOut.new(stdout_text, stderr_text)
        end
        if was_cancelled
          Log.info(:turn, "execute_stopped", id: id, ms: elapsed_ms)
          raise CommandCancelled.new(stdout_text, stderr_text, monotonic_time - started)
        end

        Log.debug(:turn, "execute_finished", id: id, exit: status&.exitstatus, ms: elapsed_ms,
                                             background: held_open || nil)
        [stdout_text, stderr_text, status, held_open]
      end
      private_class_method :run_command

      # @return [Integer] the pid of the shell, which leads its own group
      def self.spawn_logged(command, env:, cwd:, logs:, exit_code_path:)
        # Append mode: the shell and its background children share the open
        # file, and each write lands at the end.
        ios = logs.map { |path| File.open(path, "a") }
        ios.each { |io| io.flock(File::LOCK_SH) }
        ProcessGroup.spawn(SpawnEnv.sanitized_spawn_env.merge(env || {}), *Shell.argv(TaskRuntime.wrapped_shell_command(command, exit_code_path)),
                           chdir: cwd, in: File::NULL, out: ios[0], err: ios[1])
      ensure
        ios&.each(&:close)
      end
      private_class_method :spawn_logged

      # After the shell exited: a background child still holding the logs
      # (`cmd &`) gets BACKGROUND_GRACE_SEC, then its group is stopped
      # (BACKGROUND_HINT), unless it left the group (setsid) and holds them
      # still (BACKGROUND_DETACHED_HINT, left running). One that holds none
      # (`nohup cmd >f 2>&1 &`) is left alone, with no note (Leftovers.check).
      # @return [Array(Symbol, Symbol|false)] the outcome (:done, :grace,
      #   :timeout, :cancelled) and the hint (:stopped, :detached or false)
      def self.background_check(pgid, logs, deadline:, cancelled:)
        outcome = Leftovers.check(pgid, logs, grace: BACKGROUND_GRACE_SEC, stop_grace: STOP_GRACE_SEC,
                                              poll: STOP_POLL_INTERVAL_SEC, deadline: deadline, cancelled: cancelled)
        [outcome.wait, outcome.leftovers || false]
      end
      private_class_method :background_check

      # Whether some process still has one of +paths+ open from the spawn (Leftovers.held?).
      def self.held?(paths) = Leftovers.held?(paths)

      # The whole log when it is under execute.truncate_at_bytes, else its
      # head and tail only, read by seek (never the whole 100 MB).
      # @return [String, LogPreview]
      def self.read_log(path)
        return "" unless File.file?(path)

        size = File.size(path)
        # Valid UTF-8 (Utf8Scrub's rules, a bad byte "?" as the request's
        # body has it): a command's output can hold any bytes, and the turn's
        # later regex passes raise on invalid ones (the preview below is
        # scrubbed too).
        return File.binread(path).force_encoding(Encoding::UTF_8).scrub("?") if size <= truncate_at_bytes

        LogPreview.new(size, OutputGuardrails.head_tail_from_file(path: path, file_size: size, preview_bytes: preview_bytes))
      end
      private_class_method :read_log

      # A command still running at the limit becomes a task (TaskRuntime.
      # adopt +task+, a TaskRecord.running) with the logs where they are
      # (+dir+); a back-pointer in that dir names the record for the sweep. nil when it can't be adopted (the caller
      # then kills it as in :kill mode) or when it ended meanwhile (the
      # caller then reads it as finished).
      # @param early_sec [Numeric, nil] set when a message from the user ended
      #   the wait before the limit: the seconds the command had run
      # @param note [String, nil] .call's +hand_over_note+
      # @return [String, nil] the HANDED_OVER result
      def self.hand_over(task, waiter:, timeout_sec:, dir:, early_sec: nil, declared_names: nil, note: nil)
        return nil unless waiter.alive?

        record, error = TaskRuntime.adopt(task)
        return nil if error

        File.write(File.join(dir, BACK_POINTER), File.expand_path(TaskFiles.metadata_path(record.id)))
        TaskRuntime.record_exit_status(waiter, record.exit_code_path, task_id: record.id)
        # Ended between the deadline and the adopt: the record says how.
        TaskRuntime.get_record(record.id) unless waiter.alive?
        lines = [early_sec ? early_handed_over_line(early_sec) : handed_over_line(timeout_sec), "task_id: #{record.id}",
                 note || hand_over_words(early_sec, declared_names, record)].reject(&:empty?)
        { "stdout" => record.output_path, "stderr" => record.stderr_path }.each do |label, path|
          tail = TaskRuntime.output_tail_lines(path, HAND_OVER_TAIL_LINES)
          lines << "#{label} (so far, tail):\n#{tail.chomp}" unless tail.empty?
        end
        lines.join("\n")
      end

      # What a hand-over's third line says about waiting for the task: only
      # the tools the turn declares. With task_wait declared, "Wait for it";
      # with task_stop too, the stop words. With none declared: the task's
      # log and exit-code paths, checked with execute, never promising a
      # new turn (no "Wait for it", no task_wait).
      def self.hand_over_words(early_sec, declared_names, record)
        declared = declared_names.nil? ? %w[task_wait task_stop] : Array(declared_names).map(&:to_s)
        prefix = early_sec ? "Read the message first. " : ""
        if declared.include?("task_wait")
          line = "Wait for it with task_wait (it may take minutes)"
          line += declared.include?("task_stop") ? "; task_stop stops it." : "."
          return "#{prefix}#{line}"
        end

        line = "Check the task's log (#{record.output_path}) and its exit code (#{record.exit_code_path}) with execute"
        line += "; task_stop stops it" if declared.include?("task_stop")
        "#{prefix}#{line}."
      end
      private_class_method :hand_over_words

      # The kill-mode hint: only the task tools the turn declares
      # (task_create, task_wait); when no task tool is declared it names
      # nothing. The default (nil) is every tool, as today.
      def self.timeout_hint(declared_names = nil)
        declared = declared_names.nil? ? %w[task_create task_wait] : Array(declared_names).map(&:to_s)
        return "(killed at the limit)" unless declared.include?("task_create")

        if declared.include?("task_wait")
          "(killed at the limit; for a long command use task_create, then task_wait)"
        else
          "(killed at the limit; for a long command use task_create)"
        end
      end
      private_class_method :timeout_hint
      private_class_method :hand_over

      # <state dir>/execute: every command's dir (LOGS_DIRNAME).
      def self.logs_root = File.join(Paths.state_dir, LOGS_DIRNAME)

      # Once per process, at the first command (sweep_leftovers).
      def self.sweep_leftovers_once
        return if @swept

        @swept = true
        sweep_leftovers
      rescue StandardError
        nil
      end
      private_class_method :sweep_leftovers_once

      # Removes the dirs under logs_root no process holds any more: one
      # without a back-pointer, older than ORPHAN_AGE_SEC (a chi that died
      # mid-execute); one whose back-pointer's task.json is gone, or whose
      # logs are older than RETENTION_DAYS (a handed-over task long done).
      # A dir whose logs are still held is a command still running: kept.
      # The records live in each project's tmp/tasks, which the state dir
      # can't list: hence the back-pointer.
      # @return [Array<String>] the dirs removed
      def self.sweep_leftovers(now: Time.now)
        Dir.glob(File.join(logs_root, "*")).select { |dir| File.directory?(dir) }.filter_map do |dir|
          next unless leftover?(dir, now)

          FileUtils.rm_rf(dir)
          dir
        end
      end

      def self.leftover?(dir, now)
        logs = [File.join(dir, STDOUT_LOG), File.join(dir, STDERR_LOG)]
        return false if held?(logs)

        age = now - ([dir, *logs].filter_map { |path| File.mtime(path) if File.exist?(path) }.max || now)
        pointer = File.join(dir, BACK_POINTER)
        return age > ORPHAN_AGE_SEC unless File.file?(pointer)

        !File.file?(File.read(pointer).strip) || age > RETENTION_DAYS * 24 * 3600
      rescue SystemCallError
        false
      end
      private_class_method :leftover?

      # The shell still runs: TERM its group (or the shell alone, if it left
      # the group), then KILL it once the grace is over, unless +stopped+
      # (the shell reaped, the logs released) came first.
      def self.terminate_process_tree(pid, stopped:)
        ProcessGroup.stop(pid, grace: STOP_GRACE_SEC, poll: STOP_POLL_INTERVAL_SEC, leader: true, stopped: stopped)
      end
      private_class_method :terminate_process_tree

      def self.monotonic_time
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
      private_class_method :monotonic_time

      # execute.timeout_sec (SAMAGOTCHI_EXECUTE_TIMEOUT_SEC); 0 or less = the default.
      def self.timeout_seconds
        OutputGuardrails.config_positive_int("execute.timeout_sec", TIMEOUT_SEC)
      end

      # Resolves the working directory for the child process. An empty/absent
      # cwd defaults to the project root (Dir.pwd), mirroring task_runtime.
      # Relative paths are expanded against Dir.pwd; an unresolvable directory
      # returns nil so the caller can surface a friendly error.
      def self.resolve_cwd(cwd)
        value = cwd.to_s.strip
        resolved = value.empty? ? Dir.pwd : File.expand_path(value)
        Dir.exist?(resolved) ? resolved : nil
      end
      private_class_method :resolve_cwd

      def self.truncate_at_bytes
        OutputGuardrails.config_positive_int("execute.truncate_at_bytes", OutputGuardrails::DEFAULT_TRUNCATE_AT_BYTES)
      end
      private_class_method :truncate_at_bytes

      def self.preview_bytes
        OutputGuardrails.config_positive_int("execute.preview_bytes", OutputGuardrails::DEFAULT_PREVIEW_BYTES)
      end
      private_class_method :preview_bytes

      # @param content [String, LogPreview] a log read whole, or its head
      #   and tail (read_log)
      def self.output_block(label, content)
        return nil if content.nil? || content.empty?

        bytes = content.bytesize
        return "#{label}:\n#{content}" if bytes <= truncate_at_bytes && !content.is_a?(LogPreview)

        preview = if content.is_a?(LogPreview)
                    content.preview
                  else
                    OutputGuardrails.head_tail_from_string(content: content, preview_bytes: preview_bytes)
                  end

        [
          "#{label}:",
          "truncated=true",
          "preview_strategy=head_tail",
          "#{label}_bytes=#{bytes}",
          "returned_preview_bytes=#{preview.returned_preview_bytes}",
          "omitted_bytes=#{preview.omitted_bytes}",
          "[TRUNCATED_PREVIEW_HEAD]",
          preview.head,
          "[... omitted #{preview.omitted_bytes} bytes ...]",
          "[TRUNCATED_PREVIEW_TAIL]",
          preview.tail
        ].join("\n")
      end

      def self.telemetry_lines_for(content)
        OutputGuardrails.telemetry_lines_for(
          content: content,
          threshold_key: "execute.telemetry_threshold_pct",
          threshold_default: OutputGuardrails::DEFAULT_TELEMETRY_THRESHOLD_PCT,
          token_key: "estimated_tokens_for_command_output",
          pct_key: "estimated_window_pct_for_command_output"
        )
      end

      # A big log: its size, and the head and tail read by seek, which
      # output_block shows as it shows a long string's.
      class LogPreview
        attr_reader :bytesize, :preview # Integer, OutputGuardrails::PreviewParts

        def initialize(bytesize, preview)
          @bytesize = bytesize
          @preview = preview
        end

        def empty? = @bytesize.zero?
      end

      # Raised out of the wait with the hand-over's text: no read, no rm_rf.
      class HandedOver < StandardError
        attr_reader :text

        def initialize(text)
          @text = text
          super("handed over")
        end
      end

      class CommandTimedOut < StandardError
        attr_reader :stdout, :stderr

        def initialize(stdout, stderr)
          @stdout = stdout
          @stderr = stderr
          super("command timed out")
        end
      end

      class CommandCancelled < StandardError
        attr_reader :stdout, :stderr, :elapsed

        def initialize(stdout, stderr, elapsed)
          @stdout = stdout
          @stderr = stderr
          @elapsed = elapsed
          super("command stopped by the user")
        end
      end
    end
  end
end
