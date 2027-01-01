# frozen_string_literal: true

require_relative "../paths"
require_relative "../project_scope"
require_relative "../projects"
require_relative "push/attention"

module Samagotchi
  module Web
    # Projects represented by the session hub, plus the start and current
    # projects even when they have no sessions.
    module ProjectList
      module_function

      def build(summaries, start_dir:, current_root:)
        start_dir = File.expand_path(start_dir.to_s)
        default_root = ProjectScope.root_for(start_dir)
        entries = summaries.filter_map do |summary|
          next unless summary.is_a?(Hash) && !summary[:archived]

          root = summary[:project_root]
          next unless Projects.valid_root?(root)

          { root: root, updated_at: summary[:updated_at], waiting: Push::Attention.waits?(summary) }
        end
        groups = Projects.group(entries, extra_roots: [default_root, current_root])

        rows = groups.map do |group|
          root = group[:root]
          default = root == default_root
          {
            name: group[:name],
            root: root,
            root_label: Paths.tilde(root),
            dir: default ? start_dir : root,
            sessions: group[:sessions],
            waiting: group[:waiting],
            updated_at: group[:updated_at],
            default: default,
            current: root == current_root
          }
        end
        defaults, others = rows.partition { |row| row[:default] }
        defaults + others.sort_by { |row| [row[:updated_at].to_s, row[:root]] }.reverse
      end
    end
  end
end
