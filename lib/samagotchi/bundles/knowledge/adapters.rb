# frozen_string_literal: true

# The knowledge bundle's adapters (manifest.yml plugin: parts:): where a
# source's items come from. Each lists Items (#items: key, sig, title,
# pointer, path, updated_at; a refresh re-reads only the ones whose sig
# changed) and reads one's text (#text, nil to skip it).
#   FolderAdapter    a folder: inside a git work tree its tracked files
#                    only (git ls-files), else a walk; never a symlink, a
#                    file whose real path leaves the root, or one named like
#                    a secret (ctx.project.secret_name?)
#   MemoriesAdapter  chi's memories: the project's and the system ones
#                    (ctx.project's dirs), top-level .md files only
require "find"
require "open3"

class Plugin
  Item = Data.define(:key, :sig, :title, :ptr, :url, :path, :updated_at)

  class FolderAdapter
    # The text files a folder source reads by default (include:).
    DEFAULT_INCLUDE = ["**/*.{md,txt,rst,adoc,org,rb,py,js,ts,go,rs,java,kt,swift,c,h,yml,yaml,json,toml,sql,sh,html,css}",
                       "**/README", "**/README.*", "**/Makefile"].freeze
    # The project's own docs (the project-docs default source).
    DOCS_INCLUDE = ["**/*.{md,txt,rst,adoc}", "README*", "AGENTS.md", "CLAUDE.md", "CHANGELOG*"].freeze
    # A walk (no git) skips these folders, and any dot folder.
    SKIP_DIRS = %w[node_modules vendor tmp].freeze
    MAX_FILE_BYTES = 1024 * 1024
    MAX_FILES = 20_000
    GLOB = File::FNM_PATHNAME | File::FNM_EXTGLOB | File::FNM_DOTMATCH

    # Why +root+ (absolute) can't be a folder source, nil when it can: /,
    # the home folder or above it, chi's own dirs or memories (chi data
    # goes through kind chi), or a secret root (~/.ssh).
    # @param project [#chi_dirs, #memories_dir, #system_memories_dir, #secret_root?]
    def self.refusal(root, project:, home: Dir.home)
      return "#{root} is not a folder" unless File.directory?(root)

      real = File.realpath(root)
      home_real = begin File.realpath(home.to_s) rescue home.to_s end
      return "#{root} is /: add a folder inside it" if real == "/"
      return "#{root} holds the home folder: add a folder inside it" if home_real == real || home_real.start_with?("#{real}/")

      chi = [*project.chi_dirs, project.memories_dir, project.system_memories_dir].compact
      chi = chi.flat_map { |dir| [dir, (File.realpath(dir) if File.exist?(dir))].compact }
      if chi.any? { |dir| real == dir || real.start_with?("#{dir}/") || dir.start_with?("#{real}/") }
        return "#{root} is chi's own data (add memories with kind chi)"
      end
      return "#{root} holds secrets" if project.secret_root?(root) || project.secret_root?(real)

      nil
    end

    # The git calls in a folder the user added, which may be a copied
    # repository nobody vetted: its own core.fsmonitor would run a command
    # on ls-files (nothing else in its config runs one for these two).
    GIT = ["git", "-c", "core.fsmonitor=false"].freeze

    # Whether +root+ is inside a git work tree (a bare repository's dir is not).
    def self.work_tree?(root)
      out, status = Open3.capture2e(Samagotchi::GitEnv::UNSET, *GIT, "-C", root, "rev-parse", "--is-inside-work-tree")
      status.success? && out.strip == "true"
    rescue SystemCallError
      false
    end

    # The counts #items left out: by a secret name, a symlink (or a path
    # leaving the root), over MAX_FILE_BYTES, past +max_files+.
    attr_reader :skipped

    # @param root [String] the folder (absolute)
    # @param include [Array<String>] globs on the path relative to +root+
    # @param exclude [Array<String>]
    # @param tracked_only [Boolean] a folder outside git lists nothing (project-docs)
    def initialize(root, project:, include: DEFAULT_INCLUDE, exclude: [], max_files: MAX_FILES, tracked_only: false)
      @root = root
      @real = File.realpath(root)
      @project = project
      @include = include.empty? ? DEFAULT_INCLUDE : include
      @exclude = exclude
      @max_files = max_files
      @tracked_only = tracked_only
      @skipped = { secret: 0, symlink: 0, large: 0, capped: 0 }
    end

    # @return [Array<Item>]
    def items
      paths = if FolderAdapter.work_tree?(@root)
                tracked
              else
                (@tracked_only ? [] : walked)
              end
      paths = paths.select { |rel| wanted?(rel) }
      if paths.size > @max_files
        @skipped[:capped] = paths.size - @max_files
        paths = paths.first(@max_files)
      end
      paths.filter_map { |rel| item(rel) }
    end

    # The file's text (scrubbed UTF-8), nil for a binary one or one that
    # changed into a symlink since it was listed.
    def text(item)
      return nil if File.symlink?(item.path)

      Chunker.clean(File.binread(item.path, MAX_FILE_BYTES))
    rescue SystemCallError
      nil
    end

    private

    def tracked
      out, status = Open3.capture2(Samagotchi::GitEnv::UNSET, *GIT, "-C", @root, "ls-files", "-z")
      status.success? ? out.split("\0").reject(&:empty?) : []
    rescue SystemCallError
      []
    end

    def walked
      found = []
      Find.find(@root) do |path|
        rel = path.delete_prefix("#{@root}/")
        next if path == @root

        if File.directory?(path) && !File.symlink?(path)
          name = File.basename(path)
          Find.prune if name.start_with?(".") || SKIP_DIRS.include?(name)
          next
        end
        found << rel
        break if found.size > @max_files * 2
      end
      found.sort
    end

    def wanted?(rel)
      @include.any? { |glob| File.fnmatch?(glob, rel, GLOB) } && @exclude.none? { |glob| File.fnmatch?(glob, rel, GLOB) }
    end

    def item(rel)
      path = File.join(@root, rel)
      stat = File.lstat(path)
      return skip(:symlink) if stat.symlink?
      return nil unless stat.file?
      return skip(:symlink) unless File.realpath(path).start_with?("#{@real}/")
      return skip(:secret) if @project.secret_name?(rel)
      return skip(:large) if stat.size > MAX_FILE_BYTES

      Item.new(key: rel, sig: "#{stat.mtime.to_i}:#{stat.size}", title: rel, ptr: path, url: nil, path: path,
               updated_at: stat.mtime.to_i)
    rescue SystemCallError
      nil
    end

    def skip(why)
      @skipped[why] += 1
      nil
    end
  end

  class MemoriesAdapter
    # @param dirs [Hash{String => String}] scope => memories dir
    #   (ctx.project's: "project" and "system")
    def initialize(dirs)
      @dirs = dirs.compact
    end

    def skipped = {}

    # @return [Array<Item>] one per memory file (an overlay too), not index.md
    def items
      @dirs.flat_map do |scope, dir|
        next [] unless File.directory?(dir)

        Dir.children(dir).sort.filter_map do |file|
          next unless file.end_with?(".md") && file != "index.md" && !file.start_with?(".")

          path = File.join(dir, file)
          stat = File.lstat(path)
          next unless stat.file?

          name = memory_name(dir, file.delete_suffix(".md"))
          Item.new(key: "#{scope}:#{file}", sig: "#{stat.mtime.to_i}:#{stat.size}", title: "memory #{name} (#{scope})",
                   ptr: "memory_read #{name} #{scope}", url: nil, path: path, updated_at: stat.mtime.to_i)
        rescue SystemCallError
          nil
        end
      end
    end

    def text(item)
      Chunker.clean(File.binread(item.path, FolderAdapter::MAX_FILE_BYTES))
    rescue SystemCallError
      nil
    end

    private

    # An overlay (<name>.<model-key>.md) is read with its memory's name.
    def memory_name(dir, base)
      stem = base.sub(/\.[^.]+\z/, "")
      stem != base && File.file?(File.join(dir, "#{stem}.md")) ? stem : base
    end
  end
end
