# frozen_string_literal: true

class Plugin
  # One memory by the name the user gave, and where the history has it.
  class Memory
    OVERLAY = /\.([a-z0-9-]+)\z/

    attr_reader :name, :scope

    # @param name [String] as memory_read takes it; NAME.md works too
    # @param scope [String] "project" or "system"
    # @param folders [Array<String>] the scope's folder relative to the root
    #   (History#folders), today's first
    def initialize(name, scope, folders)
      @name = name.delete_suffix(".md")
      @scope = scope
      @folders = folders
    end

    def label = "#{@name} (#{@scope})"

    # The memory's own file, in each folder.
    def files = @folders.map { |folder| at(folder, "#{@name}.md") }

    # Its files in the history: its own, and its model overlays
    # (NAME.<model>.md). NAME.v2.md looks like one but can be a memory of its
    # own: it is, when index.md ever had a line for it (an overlay never gets one).
    def recorded(git)
      out, = git.run("log", "--format=", "--name-only", "--no-renames", "-z", "HEAD", "--", *@folders)
      paths = git.names(out).uniq
      paths.select { |path| files.include?(path) || (overlay?(path) && !indexed?(git, File.basename(path, ".md"))) }
    end

    private

    def at(folder, file) = folder == "." ? file : "#{folder}/#{file}"

    def overlay?(path)
      stem = File.basename(path, ".md").scrub("?")
      path.end_with?(".md") && @folders.include?(File.dirname(path)) && stem.match?(OVERLAY) && stem.sub(OVERLAY, "") == @name
    end

    def indexed?(git, name)
      escaped = name.gsub(/[.\[\]{}()*+?^$|\\]/) { |char| "\\#{char}" }
      out, = git.run("log", "-1", "--format=%h", "-G", "^- \\*\\*#{escaped}\\*\\*", "HEAD", "--",
                     *@folders.map { |folder| at(folder, History::INDEX) })
      !out.empty?
    end
  end
end
