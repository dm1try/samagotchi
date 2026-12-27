# frozen_string_literal: true

require "fileutils"
require "rbconfig"
require_relative "../pages"
require_relative "../child_env"
require_relative "../process_group"
require_relative "../agent_caller"
require_relative "../session_access/dispatch"

module Samagotchi
  module Pages
    # One run of a page: the one launch path, for `chi page run` and (Build 2)
    # chi web's Refresh alike. It takes the page's lock, starts the runner
    # (pages/runner.rb) in a process group of its own, in the pages folder,
    # with this process's environment as a worker gets it (the Bundler changes
    # undone, the spawner's keys and #cleared_keys unset, the XDG dirs
    # absolute) and the lock on fd 3 (the runner holds it too, and has a
    # deadline of its own for a launcher that dies mid-run), reads its
    # stdout and stderr through bounded readers, and cuts it at +timeout+.
    # The runner's folder is the pages folder either way; the folder the
    # caller ran in reaches the script only as Pages::LAUNCH_DIR_KEY
    # (`chi page run` passes its own; a Refresh none), never from the
    # launcher's inherited env.
    # The runner writes the output file; a cut, or a runner that ended without
    # writing one, is recorded here (Store.record_failure). Whatever the
    # script left running in its group is killed after any exit.
    # ContextFetch#run_command is the model.
    module Launch
      # This chi's lib: the runner is started from the same code (a checkout
      # or an installed gem alike).
      LIB_DIR = File.expand_path("../..", __dir__)
      BOOT = 'require "samagotchi/pages/runner"; exit Samagotchi::Pages::Runner.run(ARGV)'
      PIPE_CAP = 64 * 1024
      # How long the group gets after TERM before KILL, and the readers
      # after the exit.
      GRACE_SECONDS = 1.0
      POLL_SECONDS = 0.05
      # The runner's own deadline is the timeout + GRACE_SECONDS + this,
      # from its start: later than the launcher's cut, which wins whenever
      # the launcher is alive.
      DEADLINE_MARGIN = 2.0
      # The fd the runner gets the page's lock on.
      LOCK_FD = 3

      # +page+ the stored page after the run; +stdout+ / +stderr+ the
      # script's own words (their last 64 KB); +seconds+ the run's wall time.
      Result = Data.define(:ok, :page, :stdout, :stderr, :seconds) do
        def ok? = ok
      end

      module_function

      # @param cancelled [#call, nil] polled while the run waits: true stops
      #   the run as the cut does, recorded as "the run was stopped" (chi web
      #   stopping during a Refresh)
      # @param launch_dir [String, nil] the folder the run was asked from
      #   (`chi page run`'s), as Pages::LAUNCH_DIR_KEY; nil sets none
      # @param params [Hash] the values the run was asked for (String =>
      #   String); no shape check here — the callers check (the CLI's parse,
      #   the route) and the runner checks them against the script
      # @param strict [Boolean] a value or name that doesn't fit fails the run
      #   (`chi page run`); chi web's Refresh runs lenient
      # @raise [BadName] [Missing] [Busy]
      # @return [Result]
      def run(name, timeout: TIMEOUT_SECONDS, cancelled: nil, launch_dir: nil, params: {}, strict: true)
        Pages.check_name!(name)
        raise Missing, name unless Pages.exists?(name)

        Store.locked(name) do |lock|
          # Again under the lock: a `chi page rm` between the check above and
          # the lock removed the page, so this run writes nothing (not even
          # the lock file it just made).
          unless Pages.exists?(name)
            FileUtils.rm_f(Store.lock_path(name))
            raise Missing, name
          end
          refusal = Pages.bundled(name)&.refusal
          next refused(name, refusal) if refusal

          launch(name, timeout, lock, cancelled, launch_dir, params, strict)
        end
      end

      # A bundle page with a script that isn't as installed runs nothing: the run
      # fails with the refusal's words (Bundled::Page#refusal), the last good
      # result kept, as any failed run.
      def refused(name, refusal)
        Store.record_failure(name, message: refusal, line: nil, script_sha: Store.script_sha(name))
        Result.new(ok: false, page: Store.read(name), stdout: "", stderr: "", seconds: 0.0)
      end

      # The runner's argv: the name, the timeout (for its cut's words), its
      # own deadline in seconds, and the run's options (the values asked for
      # and whether one that doesn't fit fails the run) as one JSON object.
      def command(name, timeout, params, strict)
        [RbConfig.ruby, "-I", LIB_DIR, "-e", BOOT, name, seconds(timeout),
         seconds(timeout + GRACE_SECONDS + DEADLINE_MARGIN),
         JSON.generate("params" => params, "strict" => strict)]
      end

      # The changes to this process's env a run gets, as a worker's
      # (SessionManager::WorkerCommandPart#spawn_options, private in session_manager/worker_command.rb): an installed gem's
      # Bundler changes mapped back, the spawner's keys unset, the XDG dirs
      # absolute. PWD is set to the pages folder too: spawn's chdir doesn't
      # change it, and a script reading ENV["PWD"] would otherwise see the
      # caller's folder, so the terminal and chi web would differ.
      # The remote, worker and agent markers (#cleared_keys) are unset too,
      # and Pages::LAUNCH_DIR_KEY is +launch_dir+ (unset for nil), after them.
      def env(launch_dir = nil)
        ChildEnv.unbundled.merge(ChildEnv.unset).merge(cleared_keys.to_h { |key| [key, nil] })
                .merge(Pages::LAUNCH_DIR_KEY => launch_dir)
                .merge(Paths.absolute_xdg).merge("PWD" => Pages.scripts_dir)
      end

      # What a run never takes from its launcher, so the terminal and chi web
      # are one path: CHI_REMOTE (a run never goes remote), a worker's
      # markers (it is no worker's child) and the vendor agent markers (a
      # script's `chi send` is the owner's, even from a chi web started in an
      # agent's pane), and the launch folder (only the caller's own is set).
      # @return [Array<String>]
      def cleared_keys(env = ENV)
        [SessionAccess::Dispatch::ENV_KEY, Pages::LAUNCH_DIR_KEY, *AgentCaller::VENDOR_MARKERS.map(&:first)] +
          env.each_key.select { |key| key.start_with?(ChildEnv::WORKER_PREFIX) }
      end

      def launch(name, timeout, lock, cancelled, launch_dir, params, strict)
        before = Store.file_id(name)
        # A bundle's page runs there too: the folder may not exist yet.
        FileUtils.mkdir_p(Pages.scripts_dir)
        started = monotonic
        out_r, out_w = IO.pipe
        err_r, err_w = IO.pipe
        pid = ProcessGroup.spawn(env(launch_dir), *command(name, timeout, params, strict), chdir: Pages.scripts_dir, in: File::NULL, out: out_w,
                                                                err: err_w, LOCK_FD => lock)
        out_w.close
        err_w.close
        readers = [out_r, err_r].map { |io| ProcessGroup::PipeReader.new(io, cap: PIPE_CAP, keep: :tail) }

        status, cut = wait(pid, timeout, cancelled)
        reaped = true
        # A script's background child would hold the pipes open.
        ProcessGroup.signal(pid, "KILL")
        readers.each { |reader| reader.wait(GRACE_SECONDS) || reader.kill }
        stdout, stderr = readers.map { |reader| reader.text(Encoding::UTF_8).scrub }
        ok = record(name, status, cut, timeout, before, stderr)
        Store.remove_temporary_outputs(name)
        Result.new(ok: ok, page: Store.read(name), stdout: stdout, stderr: stderr, seconds: monotonic - started)
      ensure
        # Cut short (Ctrl-C, an exception): the group doesn't get the
        # terminal's SIGINT (pgroup), so stop and reap it here.
        abandon(pid, readers) if pid && !reaped
        [out_r, out_w, err_r, err_w].each { |io| io.close if io && !io.closed? }
      end

      # @return [Boolean] whether the run was good. A cut or a runner that
      # ended without its result is recorded here; the runner recorded the rest.
      def record(name, status, cut, timeout, before, stderr)
        sha = Store.script_sha(name)
        written = Store.file_id(name)
        fresh = !written.nil? && written != before
        normal_exit = [0, 1].include?(status&.exitstatus)
        return false if fresh && !normal_exit && Store.read(name).state == :failed

        cut = nil if cut == :timeout && fresh && normal_exit
        if cut
          message = cut == :cancelled ? "the run was stopped" : "the script was stopped after #{seconds(timeout)} s"
          Store.record_failure(name, message: message, line: nil, script_sha: sha)
          return false
        end

        if !fresh || !normal_exit
          # Not a backtrace frame: a Ruby crash ends stderr with "from …" lines.
          tail = stderr.lines.map(&:strip).reject { |line| line.empty? || line.start_with?("from ") }.last
          Store.record_failure(name, message: ["the runner ended without a result", tail].compact.join(": "), line: nil,
                                     script_sha: sha)
          return false
        end

        status.exitstatus.zero? && Store.read(name).state == :ok
      end

      # @return [Array(Process::Status|nil, Symbol|nil)] the status, and
      #   why it was cut: :timeout, :cancelled, or nil when it ended itself
      def wait(pid, timeout, cancelled = nil)
        deadline = monotonic + timeout
        loop do
          _, status = Process.wait2(pid, Process::WNOHANG)
          return [status, nil] if status
          return [stop_group(pid), :timeout] if monotonic > deadline
          return [stop_group(pid), :cancelled] if cancelled&.call

          sleep(POLL_SECONDS)
        end
      end

      # TERM the group, a grace, then KILL; the reap ends the wait.
      # @return [Process::Status, nil]
      def stop_group(pid)
        status = nil
        reaped = -> { status = Process.wait2(pid, Process::WNOHANG)&.last }
        return status if ProcessGroup.stop(pid, grace: GRACE_SECONDS, poll: POLL_SECONDS, stopped: reaped)

        status || Process.wait2(pid).last
      rescue Errno::ECHILD
        status
      end

      def abandon(pid, readers)
        stop_group(pid)
        ProcessGroup.signal(pid, "KILL")
        Array(readers).each(&:kill)
      end

      def seconds(value) = format("%g", value)

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
