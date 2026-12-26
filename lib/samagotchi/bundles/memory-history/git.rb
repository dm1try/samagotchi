# frozen_string_literal: true

class Plugin
  # Runs git on one repo and one work tree, for as long as the history's lock
  # is held: never the user's repo or git config, never a prompt, never past
  # the deadline. A failure is an Error with words for the user.
  class Git
    class Error < StandardError; end
    class TimedOut < Error; end

    # The oldest git with everything used here: GIT_CONFIG_GLOBAL is the
    # newest of it (2.32); --pathspec-from-file came to add and commit in
    # 2.25 and 2.26, maintenance.auto in 2.29, init -b in 2.28.
    OLDEST = "2.32"

    # Seconds a git past the deadline gets to end by itself after TERM (it
    # then removes its own lock files), before KILL.
    STOP_GRACE = 0.5
    CHUNK = 65_536

    # What a killed git leaves behind, relative to the git folder. Only
    # removed under the history's lock, which a running git holds too
    # (#spawn), so no live git owns one.
    LEFTOVERS = %w[index.lock next-index-*.lock HEAD.lock config.lock packed-refs.lock gc.pid gc.pid.lock refs/**/*.lock export.index*].freeze

    attr_reader :dir

    # @param dir [String] the git folder
    # @param work_tree [String] the memories folder, its real path
    # @param lock [File] the history's lock, held
    # @param seconds [Numeric] what all this object's calls may take together
    def initialize(dir:, work_tree:, lock:, seconds:)
      @dir = dir
      @work_tree = work_tree
      @lock = lock
      @deadline = now + seconds
    end

    # The same work tree, lock and deadline on another git folder.
    def for_dir(dir) = dup.tap { |git| git.instance_variable_set(:@dir, dir) }

    # @param input [String] its stdin
    # @param ok [Array<Integer>] the exit statuses that aren't a failure
    # @param env [Hash] laid over #env
    # @param from [IO, nil] its stdin instead of +input+
    # @return [Array(String, String, Integer)] stdout (UTF-8, maybe not valid), stderr, exit status
    def run(*args, input: "", ok: [0], env: {}, from: nil)
      stdin, stdin_w = from ? [from, nil] : IO.pipe
      stdout_r, stdout = IO.pipe
      stderr_r, stderr = IO.pipe
      pid = spawn(args, env, in: stdin, out: stdout, err: stderr)
      [stdin, stdout, stderr].each(&:close)
      out, err = exchange(input.b, stdin_w, stdout_r, stderr_r)
      code = wait(pid)
      pid = nil
      raise Error, "git #{args.first}: #{reason(err, code)}" unless ok.include?(code)

      [out, err, code]
    ensure
      stop(pid) if pid
      [stdin, stdin_w, stdout_r, stdout, stderr_r, stderr].each { |io| io&.close }
    end

    # The file names a `-z` command prints, as #run's stdout. A name may hold
    # bytes that aren't UTF-8, and splitting such a String raises.
    def names(out) = out.b.split("\0").map { |name| name.force_encoding(Encoding::UTF_8) }

    # Runs this git with +args+ and +other+ with +other_args+ reading its output.
    # @raise [Error] when either fails
    def pipe(args, other, other_args, env: {})
      reader, writer = IO.pipe
      pid = spawn(args, env, in: File::NULL, out: writer, err: File::NULL)
      writer.close
      other.run(*other_args, from: reader)
      code = wait(pid)
      pid = nil
      raise Error, "git #{args.first}: exit #{code}" unless code.zero?
    ensure
      stop(pid) if pid
      [reader, writer].each { |io| io&.close }
    end

    def remove_leftovers
      Dir.glob(LEFTOVERS, base: @dir).each { |name| FileUtils.rm_f(File.join(@dir, name)) }
    end

    # @raise [Error] when there is no git, or one older than OLDEST
    def check_version!
      found = run("version").first[/\d+(?:\.\d+)+/].to_s
      return if Gem::Version.new(found) >= Gem::Version.new(OLDEST)

      raise Error, "git #{found} is too old, it needs #{OLDEST} or newer"
    end

    private

    # No GIT_* variable of chi's own environment: one could name another repo
    # (chi under `git rebase --exec`), author, config or pathspec rules.
    # GIT_EXEC_PATH only says where git's own programs are.
    def env
      inherited = ENV.keys.grep(/\AGIT_/).to_h { |name| [name, nil] }
      inherited.delete("GIT_EXEC_PATH")
      Samagotchi::GitEnv::UNSET.merge(inherited).merge(
        "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_SYSTEM" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1",
        "GIT_ATTR_NOSYSTEM" => "1", "GIT_TERMINAL_PROMPT" => "0", "GIT_LITERAL_PATHSPECS" => "1", "LC_ALL" => "C"
      )
    end

    # git inherits the lock's descriptor, so when this process is killed the
    # lock stays taken until its git has ended too. It runs in the work tree:
    # the session's own folder may be gone.
    def spawn(args, extra, **streams)
      # A bare init refuses a work tree.
      work_tree = ["--work-tree=#{@work_tree}"] unless args.first == "init"
      Process.spawn(env.merge(extra), "git", "--git-dir=#{@dir}", *work_tree, *args,
                    pgroup: true, chdir: @work_tree, @lock.fileno => @lock.fileno, **streams)
    rescue Errno::ENOENT
      raise Error, File.directory?(@work_tree) ? "git not found" : "#{@work_tree} is gone"
    end

    # Feeds stdin and reads both outputs until they close.
    def exchange(input, stdin, *outputs)
      texts = outputs.to_h { |io| [io, String.new(encoding: Encoding::BINARY)] }
      open = outputs.dup
      until open.empty?
        stdin.close if stdin && !stdin.closed? && input.empty?
        writable = stdin && !stdin.closed? ? [stdin] : []
        ready = IO.select(open, writable, nil, [@deadline - now, 0].max) or raise TimedOut, "git took too long"
        input = feed(stdin, input) if ready[1].any?
        ready[0].each do |io|
          chunk = io.read_nonblock(CHUNK, exception: false)
          chunk.nil? ? open.delete(io) : (texts[io] << chunk unless chunk == :wait_readable)
        end
      end
      texts.values.map { |text| text.force_encoding(Encoding::UTF_8) }
    end

    # @return [String] what is left to write
    def feed(stdin, input)
      written = stdin.write_nonblock(input, exception: false)
      written == :wait_writable ? input : input.byteslice(written..)
    rescue Errno::EPIPE # git ended without reading it all: its exit status says why
      ""
    end

    # @return [Integer] the exit status (128 + the signal's number for a killed git)
    def wait(pid)
      until (status = reap(pid))
        raise TimedOut, "git took too long" if now > @deadline

        sleep(0.001)
      end
      status.exitstatus || (128 + status.termsig.to_i)
    end

    def reap(pid) = Process.wait2(pid, Process::WNOHANG)&.last

    def stop(pid)
      Samagotchi::ProcessGroup.stop(pid, grace: STOP_GRACE, poll: 0.01, stopped: -> { reap(pid) }, walk: false)
    end

    def reason(err, code)
      line = err.scrub("?").lines.map(&:strip).reject(&:empty?).last
      line ? line[0, 300] : "exit #{code}"
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
