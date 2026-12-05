# frozen_string_literal: true

# The knowledge bundle's github adapter (manifest.yml plugin: parts:): a
# GitHub repository (github.com only) as a source, through a shallow clone
# of the bundle's own under the catalog's clones/ folder, pulled at refresh
# (never in a search's own budget: Refresh runs it in the background).
# Auth is gh's own login (`gh auth git-credential` as the clone's and the
# fetch's credential helper): no token here, and no gh subcommand whose
# flags change between gh versions (gh repo clone --no-upstream is 2.90+).
#
# The location is model-supplied on a tool that runs unasked, so it is
# parsed strictly (GithubAdapter.parse): OWNER/REPO[@REF][:SUBPATH] or
# https://github.com/OWNER/REPO[/tree/REF[/SUBPATH]], OWNER and REPO in
# GitHub's charset, no leading "-" anywhere, REF through `git
# check-ref-format`, SUBPATH relative with no "..". Every spawn is argv (no
# shell), positionals after "--" where the command takes one, with
# GIT_TERMINAL_PROMPT=0, GIT_LFS_SKIP_SMUDGE=1, core.hooksPath=/dev/null
# and core.fsmonitor=false, killed after TIMEOUT s. The tree's files follow
# the folder rules: no symlink or submodule, a real path inside the clone,
# no secret-named file, the size and count caps, no binary.
require "digest"
require "fileutils"
require "open3"
require "time"

class Plugin
  class GithubAdapter
    # A location that can't be one, or a clone/fetch that failed: why.
    class Error < StandardError; end

    OWNER = /\A[A-Za-z0-9][A-Za-z0-9-]{0,38}\z/
    REPO = /\A[A-Za-z0-9._-]{1,100}\z/
    SHORT = %r{\A([^/@:\s]+)/([^/@:\s]+)(?:@([^:\s]+))?(?::(\S+))?\z}
    URL = %r{\Ahttps://github\.com/([^/\s]+)/([^/\s]+?)(?:\.git)?(?:/tree/([^/\s]+)(?:/(\S+?))?)?/?\z}
    TIMEOUT = 120
    # A catalog's clones: <catalog>/clones/<name>.
    CLONES = "clones"
    CLONE_NAME = /\A[A-Za-z0-9._-]+\z/
    ENV_SET = { "GIT_TERMINAL_PROMPT" => "0", "GIT_LFS_SKIP_SMUDGE" => "1" }.freeze
    # No hooks, no fsmonitor, no submodules, and only the https and ssh
    # transports (no file://, ext:: or other remote helper a repo's
    # config could name).
    SAFE = ["core.hooksPath=/dev/null", "core.fsmonitor=false", "protocol.allow=never", "protocol.https.allow=always",
            "protocol.ssh.allow=always", "submodule.recurse=false"].freeze
    GIT = ["git", *SAFE.flat_map { |setting| ["-c", setting] }].freeze
    # The clone's and the fetch's credentials: gh's login, no other helper.
    CREDENTIAL = ["-c", "credential.helper=", "-c", "credential.helper=!gh auth git-credential"].freeze
    CLONE_FLAGS = ["--depth", "1", "--single-branch", "--no-tags"].freeze
    # ls-tree modes that aren't a plain file: a symlink, a submodule.
    LINK_MODES = %w[120000 160000].freeze

    Location = Data.define(:owner, :repo, :ref, :subpath) do
      def to_s = "#{owner}/#{repo}#{"@#{ref}" if ref}#{":#{subpath}" if subpath}"

      # The clone's folder name under clones/: the repo, and a digest of
      # the whole location (two refs of one repo, a case-insensitive disk).
      def clone_name = "#{owner}__#{repo}__#{Digest::SHA256.hexdigest(to_s)[0, 8]}"
    end

    # @return [Location]
    # @raise [Error] anything but the two forms, or a part that fails its rule
    def self.parse(text)
      text = text.to_s.strip
      match = text.match(URL) || text.match(SHORT) or
        raise Error, "#{text.inspect} isn't OWNER/REPO[@REF][:SUBPATH] or https://github.com/OWNER/REPO[/tree/REF[/PATH]]"

      owner, repo, ref, subpath = match.captures
      raise Error, "#{owner.inspect} isn't a GitHub owner" unless owner.match?(OWNER)
      raise Error, "#{repo.inspect} isn't a GitHub repository name" if !repo.match?(REPO) || %w[. ..].include?(repo) || repo.start_with?("-")

      Location.new(owner: owner, repo: repo, ref: ref && check_ref!(ref), subpath: subpath && check_subpath!(subpath))
    end

    def self.check_ref!(ref)
      if ref.start_with?("-") || ref.include?("..") || ref.match?(/\s|[[:cntrl:]]/)
        raise Error, "ref #{ref.inspect} isn't a branch or tag name"
      end

      _out, status = Open3.capture2e(Samagotchi::GitEnv::UNSET, "git", "check-ref-format", "--allow-onelevel", ref)
      raise Error, "ref #{ref.inspect} isn't a branch or tag name" unless status.success?

      ref
    rescue SystemCallError => e
      raise Error, "git: #{e.message}"
    end

    def self.check_subpath!(subpath)
      path = subpath.delete_suffix("/")
      if path.empty? || path.start_with?("-", "/") || path.split("/").any? { |part| part.empty? || part == ".." || part.start_with?("-") } ||
         path.match?(/[[:cntrl:]]/)
        raise Error, "path #{subpath.inspect} isn't a folder inside the repository"
      end

      path
    end

    attr_reader :skipped

    # A github source's clone: <catalog_dir>/clones/<name>, nil for a name
    # that isn't the bundle's own.
    def self.clone_dir(catalog_dir, source)
      name = source["clone"].to_s
      name.match?(CLONE_NAME) && !name.start_with?(".") ? File.join(catalog_dir, CLONES, name) : nil
    end

    # A removed github source's clone goes, unless a source of the +catalog+
    # still names it (the location added again). Also when a refresh finds
    # its source removed: its fetch may have renamed a clone into place
    # after knowledge_remove deleted it.
    def self.drop_clone(catalog, source)
      dir = clone_dir(catalog.dir, source) or return
      FileUtils.rm_rf(dir) if catalog.sources.none? { |entry| entry["clone"] == source["clone"] }
    end

    # @param source [Hash] the catalog's record (location, include, exclude)
    # @param dir [String] the clone's folder (the bundle's own)
    def initialize(source, dir:, project:, max_files: FolderAdapter::MAX_FILES, timeout: TIMEOUT)
      @location = GithubAdapter.parse(source["location"])
      @dir = dir
      @project = project
      include = Array(source["include"])
      @include = include.empty? ? FolderAdapter::DEFAULT_INCLUDE : include
      @exclude = Array(source["exclude"])
      @max_files = max_files
      @timeout = timeout
      @skipped = { secret: 0, symlink: 0, large: 0, capped: 0 }
    end

    # Pull the clone (a failing fetch clones again), then list its tree.
    # @return [Array<Item>]
    def items
      sync!
      commit, time = head
      real = File.realpath(@dir)
      entries = tree.select { |_mode, path| wanted?(path) }
      links = entries.select { |mode, _path| LINK_MODES.include?(mode) }
      @skipped[:symlink] += links.size
      entries -= links
      if entries.size > @max_files
        @skipped[:capped] = entries.size - @max_files
        entries = entries.first(@max_files)
      end
      entries.filter_map { |_mode, path| item(path, real, commit, time) }
    end

    def text(item)
      return nil if File.symlink?(item.path)

      Chunker.clean(File.binread(item.path, FolderAdapter::MAX_FILE_BYTES))
    rescue SystemCallError
      nil
    end

    private

    def sync!
      if File.directory?(File.join(@dir, ".git"))
        fetched = git(*CREDENTIAL, "fetch", "--depth", "1", "--no-tags", "origin", "--", @location.ref || "HEAD").first
        return if fetched && git("reset", "-q", "--hard", "FETCH_HEAD").first

        FileUtils.rm_rf(@dir)
      end
      clone!
    end

    # Plain git with gh's credential helper (the pull's auth), the SAFE
    # -c's on the clone's own process (they reach its checkout; every later
    # spawn passes them again), origin the https URL the pull fetches. The
    # validated OWNER/REPO and the bundle's own folder after "--".
    def clone!
      FileUtils.mkdir_p(File.dirname(@dir), mode: 0o700)
      partial = "#{@dir}.partial"
      FileUtils.rm_rf(partial)
      name = "#{@location.owner}/#{@location.repo}"
      flags = CLONE_FLAGS + (@location.ref ? ["--branch", @location.ref] : [])
      ok, out = run([*GIT, *CREDENTIAL, "clone", *flags, "--", "https://github.com/#{name}.git", partial])
      raise Error, "git clone #{name}: #{fatal_line(out)}" unless ok

      File.rename(partial, @dir)
    ensure
      FileUtils.rm_rf(partial) if partial
    end

    def head
      ok, out = git("log", "-1", "--format=%H %ct")
      raise Error, "git log: #{last_line(out)}" unless ok

      commit, time = out.split
      [commit, time.to_i]
    end

    # [[mode, path], …] of HEAD's files (a symlink's and a submodule's too,
    # for the count), each blob's sha kept in @shas.
    def tree
      ok, out = git("ls-tree", "-r", "-z", "--full-tree", "HEAD")
      raise Error, "git ls-tree: #{last_line(out)}" unless ok

      @shas = {}
      out.split("\0").filter_map do |line|
        meta, path = line.split("\t", 2)
        mode, type, sha = meta.to_s.split
        next unless path && (type == "blob" || LINK_MODES.include?(mode))

        @shas[path] = sha
        [mode, path]
      end
    end

    def wanted?(path)
      rel = relative(path) or return false
      @include.any? { |glob| File.fnmatch?(glob, rel, FolderAdapter::GLOB) } &&
        @exclude.none? { |glob| File.fnmatch?(glob, rel, FolderAdapter::GLOB) }
    end

    # +path+ inside the source's SUBPATH, relative to it; nil outside.
    def relative(path)
      return path unless @location.subpath

      path.delete_prefix("#{@location.subpath}/") if path.start_with?("#{@location.subpath}/")
    end

    def item(path, real, commit, time)
      local = File.join(@dir, path)
      stat = File.lstat(local)
      return skip(:symlink) if stat.symlink?
      return nil unless stat.file?
      return skip(:symlink) unless File.realpath(local).start_with?("#{real}/")
      return skip(:secret) if @project.secret_name?(path)
      return skip(:large) if stat.size > FolderAdapter::MAX_FILE_BYTES

      name = "#{@location.owner}/#{@location.repo}"
      Item.new(key: path, sig: @shas.fetch(path), title: path, ptr: "#{name}:#{path}",
               url: "https://github.com/#{name}/blob/#{commit}/#{path}", path: local, updated_at: time)
    rescue SystemCallError
      nil
    end

    def skip(why)
      @skipped[why] += 1
      nil
    end

    def git(*args) = run([*GIT, "-C", @dir, *args])

    # [success, output] of +argv+ (no shell), killed with its process
    # group after @timeout s.
    def run(argv)
      Open3.popen2e(Samagotchi::GitEnv::UNSET.merge(ENV_SET), *argv, pgroup: true) do |stdin, out, wait|
        stdin.close
        reader = Thread.new { out.read }
        unless wait.join(@timeout)
          begin
            Process.kill("KILL", -wait.pid)
          rescue Errno::ESRCH
            # gone in between
          end
          wait.join
          raise Error, "#{command_name(argv)} took over #{@timeout} s"
        end
        [wait.value.success?, reader.value.to_s]
      end
    rescue SystemCallError => e
      raise Error, "#{argv.first}: #{e.message}"
    end

    # "git clone", "gh api": the command and its subcommand, skipping the
    # global -c/-C flags and their values (a gh call has only its subcommand).
    def command_name(argv)
      command, *tokens = argv
      while (token = tokens.first) && %w[-c -C].include?(token)
        tokens.shift(2)
      end
      subcommand = tokens.first
      subcommand ? "#{command} #{subcommand}" : command
    end

    def last_line(out) = out.to_s.lines.map(&:strip).reject(&:empty?).last.to_s[0, 300]

    # git clone's first "fatal:" line (its last is often the generic "and
    # the repository exists."), else its last line.
    def fatal_line(out) = out.to_s.lines.map(&:strip).find { |line| line.start_with?("fatal:") }&.slice(0, 300) || last_line(out)
  end
end
