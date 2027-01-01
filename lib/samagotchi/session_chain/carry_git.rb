# frozen_string_literal: true

require_relative "../git_env"
require_relative "../git_head"
require_relative "../memory_paths"
require_relative "../process_group"

module Samagotchi
  module SessionChain
    # What git says of the files a continued session wrote or edited
    # (CarryFacts): only the repositories those files are in are asked, two
    # calls each, EACH_SEC a call and ALL_SEC for all of them. A git that
    # fails or is too slow leaves its files :unknown, never the continue
    # waiting. It takes no lock and runs no fsmonitor.
    class CarryGit
      EACH_SEC = 1.0
      ALL_SEC = 1.8
      POLL_SEC = 0.005
      STOP_GRACE_SEC = 0.05
      COMMAND = %w[git --no-optional-locks --literal-pathspecs -c core.fsmonitor=false].freeze

      # One file: its +path+ as given, its +root+ (the work tree, or the
      # folder that is gone; nil: in no repository), the +branch+ there, the
      # path +shown+ under the root, and its +state+:
      #   :changed, :new, :deleted  not committed
      #   :ignored                  git ignores it
      #   :clean                    committed, or put back as it was
      #   :gone                     not there, and git knows nothing of it
      #   :folder_gone              not there, nor is the folder +root+
      #   :no_git                   in no repository
      #   :unknown                  git didn't answer in time
      State = Data.define(:path, :root, :branch, :shown, :state)

      # @param command [Array<String>] git and its options (a spec's own)
      def initialize(command: COMMAND, each_sec: EACH_SEC, all_sec: ALL_SEC)
        @command = command
        @each_sec = each_sec
        @left = all_sec
      end

      # @param paths [Array<String>] absolute, each once
      # @return [Hash{String => State}] by path
      def states(paths)
        found = {}
        in_repos = Hash.new { |hash, root| hash[root] = {} }
        paths.each do |path|
          real = real_path(path)
          root = MemoryPaths.work_tree_root(File.dirname(real))
          if root then in_repos[root][path] = real.delete_prefix("#{root}/")
          else found[path] = outside(path, real)
          end
        end
        in_repos.each { |root, shown| found.merge!(repo_states(root, shown)) }
        found
      end

      private

      def repo_states(root, shown)
        branch = GitHead.branch(root)
        names = shown.values
        changes = git(root, "status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all", "--", *names)
        tracked = changes && git(root, "ls-files", "-z", "--", *names)
        changed = entries(changes).to_h { |entry| [entry[3..], entry[0, 2]] }
        known = entries(tracked).to_set
        shown.to_h do |path, name|
          state = tracked ? state(path, changed[name], known.include?(name)) : :unknown
          next [path, outside(path, File.join(root, name))] if state == :gone

          [path, State.new(path: path, root: root, branch: branch, shown: name, state: state)]
        end
      end

      def state(path, mark, tracked)
        there = File.exist?(path)
        return there ? :changed : :deleted if mark && mark != "??"
        return :new if mark
        return :clean if tracked

        there ? :ignored : :gone
      end

      # A file git doesn't know. One that isn't there whose folder isn't
      # either (a removed worktree) goes under the topmost folder that is gone.
      def outside(path, real)
        base = { path: path, branch: nil, shown: path }
        return State.new(**base, root: nil, state: :no_git) if File.exist?(path)

        gone = File.dirname(real)
        return State.new(**base, root: nil, state: :gone) if File.directory?(gone)

        gone = File.dirname(gone) until File.directory?(File.dirname(gone))
        State.new(**base, root: gone, state: :folder_gone)
      end

      # +path+ with the folders that are there resolved, as git wants it (it
      # refuses a path through a symbolic link); the file itself may be one.
      def real_path(path)
        dir = File.dirname(path)
        rest = [File.basename(path)]
        until File.directory?(dir) || dir == File.dirname(dir)
          rest.unshift(File.basename(dir))
          dir = File.dirname(dir)
        end
        File.join(File.realpath(dir), *rest)
      rescue SystemCallError
        path
      end

      def entries(out) = out.to_s.split("\0")

      # @return [String, nil] what git printed; nil when it failed, is not
      #   there, or the time is up
      def git(root, *args)
        return nil unless @left.positive?

        started = ProcessGroup.monotonic
        run(root, args, [@each_sec, @left].min)
      rescue SystemCallError
        nil
      ensure
        @left -= ProcessGroup.monotonic - started if started
      end

      def run(root, args, seconds)
        out, input = IO.pipe
        pid = ProcessGroup.spawn(GitEnv::UNSET, *@command, "-C", root, *args, in: File::NULL, out: input, err: File::NULL)
        input.close
        reader = ProcessGroup::PipeReader.new(out)
        status = nil
        reaped = -> { status ||= Process.wait2(pid, Process::WNOHANG)&.last }
        ended = ProcessGroup.wait_for(-> { reaped.call && reader.done? }, seconds, POLL_SEC, method(:sleep))
        reader.text.dup.force_encoding(Encoding::UTF_8).scrub if ended && status.success?
      ensure
        if pid && !ended
          ProcessGroup.stop(pid, grace: STOP_GRACE_SEC, kill_wait: STOP_GRACE_SEC, poll: POLL_SEC, walk: false,
                                 stopped: -> { reaped.call && !ProcessGroup.group_alive?(pid) })
        end
        reader&.finish(poll: 0, grace: STOP_GRACE_SEC)
        [out, input].compact.each(&:close)
      end
    end
  end
end
