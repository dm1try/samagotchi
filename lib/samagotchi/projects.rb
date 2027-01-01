# frozen_string_literal: true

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
      entries.each do |entry|
        next unless entry.is_a?(Hash)

        root = entry[:root]
        next unless valid_root?(root)

        (groups[root] ||= []) << entry
      end
      extra_roots.each { |root| groups[root] ||= [] if valid_root?(root) }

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

    # Whether +root+ is an existing folder and its own project root.
    def valid_root?(root)
      return false unless root.is_a?(String) && !root.empty?

      File.directory?(root) && ProjectScope.root_for(root) == root
    rescue SystemCallError, ArgumentError
      false
    end
  end
end
