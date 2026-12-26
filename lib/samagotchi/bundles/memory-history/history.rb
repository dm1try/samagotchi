# frozen_string_literal: true

class Plugin
  # The history of one memories folder: a git repo in the bundle's data
  # folder whose work tree is that folder. Every call takes the repo's lock,
  # so the workers of all sessions commit one after another.
  class History
    # Another worker held the lock for longer than LOCK_WAIT.
    class Busy < StandardError; end

    # A commit made. problem: why a part of the change isn't in it, or nil.
    Commit = Data.define(:source, :files, :id, :problem)

    REPO = "history.git"
    # A new repo is built here and renamed to REPO when it is complete.
    NEW = "history.git.new"
    # The repo being replaced. It exists only once NEW is complete (or REPO
    # is being deleted), see #finish_swap.
    OLD = "history.git.old"
    LOCK = "history.lock"
    # In REPO: the memories folder it is the history of.
    ROOT_FILE = "memories-root"
    # In REPO: git's list of files for an export, apart from its own.
    EXPORT_INDEX = "export.index"
    INDEX = "index.md"

    LOCK_WAIT = 2
    LIMIT = 5
    # The first commit holds every memory; a cleanup reads every object.
    LONG_LIMIT = 30
    LOOSE_OBJECTS = 2_000

    # Not in the history. A removed memory goes to the trash folder: its text
    # must not come back through there.
    EXCLUDE = <<~TEXT
      /.bundles/.trash/
      /.bundles/*.lock
      .index.lock
      *.tmp
      .DS_Store
    TEXT

    # Bytes in, the same bytes out, whatever a .gitattributes in the memories says.
    ATTRIBUTES = "* -text -filter -ident -export-subst -export-ignore !working-tree-encoding !diff\n"

    # Laid over the config `git init` writes (it asks the disk about case and
    # Unicode names). A repeated key's last value counts.
    CONFIG = <<~TEXT
      [core]
      \tbare = false
      \tfilemode = false
      \tquotepath = false
      \tautocrlf = false
      \texcludesFile = #{File::NULL}
      \tattributesFile = #{File::NULL}
      \thooksPath = #{File::NULL}
      [user]
      \tname = chi memory-history
      \temail = memory-history@localhost
      [commit]
      \tgpgsign = false
      [gc]
      \tauto = 0
      [maintenance]
      \tauto = false
    TEXT

    attr_reader :root

    # @return [Array<String>] the changed files #record left out, because
    #   this process may not read them (relative to the root)
    attr_reader :left_out

    # @param data_dir [String] the bundle's data folder
    # @param memories_dir [String] the memories folder (it exists)
    # @param session_id [String, nil] for the first commit
    def initialize(data_dir, memories_dir, session_id: nil)
      @data_dir = data_dir
      @root = File.realpath(memories_dir)
      @session_id = session_id
      @left_out = []
    end

    # Commits what changed since the last commit; makes the repo first when
    # there is none, and then its first commit holds everything.
    # @param source [String] the commit's Source: line
    # @param lines [Hash{String=>String, nil}] its other lines; nil: left out
    # @param targets [Array<String>, nil] absolute paths a tool writes: commits
    #   only them and what the tool changes with them (nil: every change)
    # @return [Array<Commit>]
    def record(source, lines, targets: nil)
      locked do |lock|
        first = File.directory?(repo) ? nil : start(lock)
        git = open_repo(lock)
        paths = changed(git)
        paths = paths.select(&with_targets(git, targets.filter_map { |path| relative(path) })) if targets
        [first, (commit(git, source, lines, paths, whole: targets.nil?) unless paths.empty?)].compact
      end
    end

    # Whether +path+ is in the memories folder.
    def holds?(path) = !relative(path).nil?

    # Packs the repo when it holds many loose objects: git's own background
    # job is off, it would run outside the lock.
    # @return [Integer, nil] the loose objects it packed
    def tidy
      return unless File.directory?(repo)

      locked do |lock|
        loose = Dir.glob("objects/[0-9a-f][0-9a-f]/*", base: repo).size
        next if loose <= LOOSE_OBJECTS

        open_repo(lock, seconds: LONG_LIMIT).run("gc", "--quiet")
        loose
      end
    end

    # Runs the block with a Git to read the repo.
    # @return the block's value; nil when there is no history yet
    def read(seconds: LIMIT)
      locked { |lock| yield open_repo(lock, seconds: seconds) if File.directory?(repo) }
    end

    # Writes the files of +commit+ into the new folder +dir+.
    def export(git, commit, dir)
      FileUtils.mkdir_p(File.dirname(dir))
      Dir.mkdir(dir, 0o700)
      index = { "GIT_INDEX_FILE" => File.join(repo, EXPORT_INDEX) }
      git.run("read-tree", commit, env: index)
      git.run("checkout-index", "--all", "--prefix=#{dir}/", env: index)
    ensure
      FileUtils.rm_f(File.join(repo, EXPORT_INDEX))
    end

    # A memories folder as the history names it, and the names it had before:
    # `chi project init` renames a project's folder and leaves a link.
    # @param dir [String] absolute
    # @return [Array<String>] relative to the root ("." for the root), today's first
    def folders(dir)
      return ["."] if File.directory?(dir) && File.realpath(dir) == @root

      today = File.directory?(dir) ? File.realpath(dir) : dir
      links = Dir.glob("projects/*", base: @root).select do |path|
        link = File.join(@root, path)
        File.symlink?(link) && File.directory?(link) && File.realpath(link) == today
      end
      [relative(today), *links].compact
    end

    # Every changed path, relative to the root, less what git can't take by name:
    # - "folder/", a git repo of its own: git can't look into it;
    # - a file gone because its folder is a link now (`chi project init`):
    #   adding the link takes the folder's files out.
    def changed(git)
      out, = git.run("status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames", "--ignore-submodules=all")
      git.names(out).map { |entry| entry.byteslice(3..) }.reject { |path| path.b.end_with?("/") || behind_link?(path) }
    end

    def repo = File.join(@data_dir, REPO)

    private

    # Runs the block with the lock held, and the repo folders in order.
    # @raise [Busy]
    def locked
      FileUtils.mkdir_p(@data_dir) # someone may have deleted it while this worker runs
      File.open(File.join(@data_dir, LOCK), File::RDWR | File::CREAT, 0o600) do |lock|
        deadline = now + LOCK_WAIT
        until lock.flock(File::LOCK_EX | File::LOCK_NB)
          raise Busy, "another session is writing the history" if now > deadline

          sleep(0.01)
        end
        finish_swap
        yield lock
      end
    end

    # After a kill: OLD says that NEW was complete, so the swap is finished;
    # NEW without OLD is half built. No old text stays behind either way.
    def finish_swap
      old = File.join(@data_dir, OLD)
      new = File.join(@data_dir, NEW)
      if File.directory?(old)
        File.rename(new, repo) if File.directory?(new) && !File.directory?(repo)
        FileUtils.rm_r(old)
      end
      FileUtils.rm_r(new) if File.directory?(new)
    end

    def open_repo(lock, seconds: LIMIT)
      recorded = File.binread(File.join(repo, ROOT_FILE)).force_encoding(@root.encoding)
      unless recorded == @root
        raise Git::Error, "the history in #{repo} is of #{recorded}, and this session's memories are in #{@root}"
      end

      Git.new(dir: repo, work_tree: @root, lock: lock, seconds: seconds).tap(&:remove_leftovers)
    end

    # The repo with its first commit; it gets its name only when that is made,
    # so a repo that exists always has a commit.
    def start(lock)
      git = Git.new(dir: File.join(@data_dir, NEW), work_tree: @root, lock: lock, seconds: LONG_LIMIT)
      git.check_version!
      create(git)
      made = commit(git, "start", { "Seen-by-session" => @session_id }, changed(git), whole: true, allow_empty: true)
      File.rename(git.dir, repo)
      made
    end

    def create(git)
      Dir.mkdir(git.dir, 0o700)
      git.run("init", "--quiet", "--bare", "--template=", "--initial-branch=main")
      File.write(File.join(git.dir, "config"), CONFIG, mode: "a")
      FileUtils.mkdir_p(File.join(git.dir, "info"))
      File.write(File.join(git.dir, "info", "exclude"), EXCLUDE)
      File.write(File.join(git.dir, "info", "attributes"), ATTRIBUTES)
      File.binwrite(File.join(git.dir, ROOT_FILE), @root)
    end

    FROM_STDIN = ["--pathspec-from-file=-", "--pathspec-file-nul"].freeze
    NOTHING = /nothing to commit|nothing added to commit|no changes added to commit/

    # Leaves a file that can't be read out (#left_out): git would refuse it
    # each time, and with it every other path of an --only commit.
    # @param whole [Boolean] commit everything staged: a file git can't take
    #   doesn't stop the others. Else +paths+ alone.
    # @return [Commit, nil] nil when the change was undone meanwhile
    def commit(git, source, lines, paths, whole:, allow_empty: false)
      unreadable, paths = paths.partition { |path| unreadable?(path) }
      @left_out |= unreadable
      paths, problem = stage(git, paths)
      return if paths.empty? && !allow_empty

      args = ["commit", "--cleanup=verbatim", "-m", title(source, lines, paths), "-m", trailers({ "Source" => source, **lines })]
      args << "--allow-empty" if allow_empty
      args.push("--only", *FROM_STDIN) unless whole
      out, err, code = git.run(*args, input: whole ? "" : list(paths), ok: [0, 1])
      if code == 1
        raise Git::Error, "git add: #{problem}" if problem
        return if "#{out}#{err}".scrub("?").match?(NOTHING)

        raise Git::Error, "git commit: #{"#{err}#{out}".scrub("?").lines.first.to_s.strip}"
      end
      Commit.new(source: source, files: paths.size, id: out[/\A\[[^\]]* (\h+)\]/, 1], problem: problem)
    end

    # @return [Array(Array<String>, String)] the paths staged, and why git
    #   left one out (nil: it took them all)
    def stage(git, paths)
      return [paths, nil] if paths.empty?

      add = ["add", "--all", "--ignore-errors", *FROM_STDIN]
      _, problem, code = git.run(*add, input: list(paths), ok: [0, 1, 128])
      if code == 128 # nothing is staged: a new file is gone again since git listed it
        paths &= changed(git)
        _, problem, code = git.run(*add, input: list(paths), ok: [0, 1])
      end
      [paths, (problem.scrub("?").lines.first.to_s.strip unless code.zero?)]
    end

    def list(paths) = paths.map { |path| "#{path}\0" }.join

    # "tool: memory_write notes.md", "turn: a.md and 2 more": for a reader of
    # `git log`; the lines below it are the contract.
    def title(source, lines, paths)
      return "start: #{paths.size} files" if source == "start"

      main = paths.find { |path| File.basename(path) != INDEX } || paths.first
      more = (paths - [main]).reject { |path| File.basename(path) == INDEX }.size
      one_line(["#{source}:", lines["Tool"], main, ("and #{more} more" if more.positive?)].compact.join(" "))
    end

    def trailers(lines)
      lines.compact.map { |key, value| "#{key}: #{one_line(value.to_s)}" }.join("\n")
    end

    # A name with a line break must not add a line of its own.
    def one_line(text) = text.scrub("?").gsub(/[[:cntrl:]]+/, " ")

    # Picks, of the changed paths, +targets+ (relative), the index.md beside
    # each, and a removed memory's model overlays (NAME.<model>.md), which
    # memory_write takes away with it.
    def with_targets(git, targets)
      same = if folds_case?(git)
               ->(path) { path.valid_encoding? ? path.downcase : path }
             else
               :itself.to_proc
             end
      removed = targets.reject { |path| present?(path) }.map { |path| same.call(path.delete_suffix(".md")) }
      folders = targets.map { |path| same.call(File.dirname(path)) }
      targets = targets.map(&same)
      lambda do |path|
        targets.include?(same.call(path)) || (folders.include?(same.call(File.dirname(path))) && File.basename(path) == INDEX) ||
          (path.scrub("?").match?(/\.[a-z0-9-]+\.md\z/) && removed.include?(same.call(path.sub(/\.[a-z0-9-]+\.md\z/, ""))) && !present?(path))
      end
    end

    # Whether git takes N.md and n.md for one file, as the disk does (`git init`
    # asked it). After a rename from one to the other it goes on with the old name.
    def folds_case?(git) = File.read(File.join(git.dir, "config")).match?(/^\s*ignorecase = true$/)

    def behind_link?(path)
      folder = File.dirname(path)
      folder != "." && (File.symlink?(File.join(@root, folder)) || behind_link?(folder))
    end

    def present?(path)
      file = File.join(@root, path)
      File.exist?(file) || File.symlink?(file)
    end

    # Whether +path+ is there without the right to read it. A link's own text
    # always can be read, and a file that is gone is a change like any other.
    def unreadable?(path)
      file = File.join(@root, path)
      !File.lstat(file).symlink? && !File.readable?(file)
    rescue Errno::EACCES # its folder
      true
    rescue SystemCallError
      false
    end

    # +path+ as git names it: relative to the root, with the links in its
    # folder resolved (`chi project init` leaves links in projects/). The file
    # itself may be a link: git keeps the link. nil outside the root.
    def relative(path)
      # The name as it is on disk: on a disk that folds case, NOTES.md opens notes.md.
      path = File.realpath(path) if File.exist?(path) && !File.symlink?(path)
      folder = File.dirname(File.expand_path(path))
      rest = [File.basename(path)]
      until File.directory?(folder)
        rest.unshift(File.basename(folder))
        folder = File.dirname(folder)
      end
      full = File.join(File.realpath(folder), *rest)
      full.delete_prefix("#{@root}/") if full.start_with?("#{@root}/")
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
