# frozen_string_literal: true

require_relative "log_line"
require_relative "project_scope"

module Samagotchi
  # The project roots behind session and memory listings. A project is a
  # folder that ProjectScope calls its own root; sessions in worktrees and
  # subfolders belong to that one row.
  module Projects
    module_function

    # Group entries by root, with an empty row for each extra root that has
    # no session. Entries are {root:, updated_at:, waiting:}; the row keeps
    # the newest activity and counts the waiting entries.
    def group(entries, extra_roots: [])
      groups = {}
      checked = {}
      valid = ->(root) { checked.fetch(root) { checked[root] = valid_root?(root) } }
      entries.each do |entry|
        next unless entry.is_a?(Hash)

        root = entry[:root]
        next unless valid.call(root)

        (groups[root] ||= []) << entry
      end
      extra_roots.each { |root| groups[root] ||= [] if valid.call(root) }

      groups.map do |root, sessions|
        {
          name: File.basename(root),
          root: root,
          sessions: sessions.size,
          waiting: sessions.count { |entry| entry[:waiting] },
          updated_at: sessions.map { |entry| entry[:updated_at] }.compact.max_by(&:to_s)
        }
      end
    end

    # Whether +path+ resolves inside +dir+, following symlinks on both.
    def inside?(path, dir)
      root = File.realpath(dir)
      real = File.realpath(path)
      real == root || real.start_with?(File.join(root, ""))
    rescue SystemCallError, ArgumentError # degrade-ok: an unreadable path is not a readable file
      false
    end

    # One safe output line for a project name, folder or card. Reuse the
    # log's escaping for controls, including U+2028 and U+2029, then collapse
    # ordinary whitespace so a folder name cannot add a row.
    def one_line(text)
      LogLine.escape_controls(LogLine.clean(text.to_s)).gsub(/\s+/, " ").strip
    end

    # Whether +root+ is an existing folder and its own project root.
    def valid_root?(root)
      return false unless root.is_a?(String) && !root.empty?

      File.directory?(root) && ProjectScope.root_for(root) == root
    rescue SystemCallError, ArgumentError
      false
    end
  end
end
