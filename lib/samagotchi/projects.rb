# frozen_string_literal: true

require_relative "log_line"
require_relative "memory_paths"
require_relative "muted_memories"
require_relative "paths"
require_relative "project_scope"
require_relative "session"

module Samagotchi
  # The project roots behind session and memory listings. A project is a
  # folder that ProjectScope calls its own root; sessions in worktrees and
  # subfolders belong to that one row.
  module Projects
    module_function

    CARD_LIMIT = 200
    UNRESOLVED_OWN_PROJECT = Object.new.freeze
    private_constant :UNRESOLVED_OWN_PROJECT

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

    # The rows including the caller's project even when it has no saved session.
    def project_rows(peers, entries: nil, own_project: UNRESOLVED_OWN_PROJECT)
      return [] unless peers&.session_id

      entries ||= session_entries(peers).first
      root = own_project.equal?(UNRESOLVED_OWN_PROJECT) ? own_project(peers) : own_project
      group(entries, extra_roots: [root])
    end

    # The one of +rows+ +requested+ names: a name or a folder as a listing shows them.
    # @return [Hash, String] the row, or an error line
    def find_project(rows, requested)
      folder = File.expand_path(requested)
      folder = File.realpath(folder) if File.directory?(folder)
      matches = rows.select do |row|
        row[:root] == folder || row[:name] == requested ||
          one_line(Paths.tilde(row[:root])) == requested || one_line(row[:name]) == requested
      end
      names = rows.map { |row| one_line(row[:name]) }.uniq.join(", ")
      return "Error: unknown project '#{one_line(requested)}'; list_projects shows: #{names}" if matches.empty?
      return matches.first if matches.one?

      folders = matches.map { |row| one_line(Paths.tilde(row[:root])) }.join(", ")
      "Error: project '#{one_line(requested)}' is ambiguous: #{folders}; use a folder from list_projects"
    end

    # Every project's rows, newest first, with its card and memories directory.
    # The caller supplies the session's state dir, own project and hidden memories.
    def rows(state_dir:, own_project:, muted: [])
      entries, = session_entries_for(state_dir)
      group(entries, extra_roots: [own_project]).map do |row|
        dir = memory_dir(row[:root])
        row.merge(card: card_for(row[:root], muted: muted, dir: dir), memories_dir: dir)
      end.sort_by { |row| [row[:updated_at].to_s, row[:root]] }.reverse
    end

    # The sessions behind the rows, newest first, and how many have no project.
    # @return [Array(Array<Hash>, Integer)]
    def session_entries(peers)
      session_entries_for(peers.state_dir || Session.default_state_dir)
    end

    def session_entries_for(state_dir)
      cache = {}
      entries = []
      outside = 0
      Session.list(state_dir: state_dir).each do |session|
        next if session.archived || session.test_run || session.delegate? || session.scratch || session.damaged

        root = session.project_root(cache: cache)
        if root.nil?
          outside += 1
          next
        end
        entries << { id: session.id, root: root, updated_at: session.updated_at, waiting: waiting?(session) }
      end
      [entries, outside]
    end
    private_class_method :session_entries_for

    def waiting?(session)
      question = PendingQuestion.from_file(session.pending_question)
      !!(question&.id && !question.relayed_to)
    end
    private_class_method :waiting?

    def own_project(peers)
      root = peers.project_root if peers.respond_to?(:project_root)
      root ||= own_session(peers)&.project_root
      root || ProjectScope.root_for(peers.cwd)
    end

    def own_session(peers)
      Session.load(peers.session_id, state_dir: peers.state_dir || Session.default_state_dir)
    rescue StandardError # degrade-ok: a gone or damaged caller only loses its project hint
      nil
    end
    private_class_method :own_session

    def memory_dir(root)
      MemoryPaths.project_dir(cwd: root)
    rescue StandardError # degrade-ok: a conflicting or unreadable id means no directory
      nil
    end
    private_class_method :memory_dir

    def card_for(root, muted: [], dir: nil)
      return nil if MutedMemories.muted?("project_card", muted)

      dir ||= memory_dir(root)
      return nil unless dir

      path = File.join(dir, "project_card.md")
      return nil unless File.file?(path) && inside?(path, dir)

      text = File.read(path, encoding: "UTF-8")
      text = text.scrub unless text.valid_encoding?
      lines = text.each_line.map(&:strip)
      if lines.first == "---"
        lines = lines.drop(1).drop_while { |text| text != "---" }
        lines = lines.drop(1) unless lines.empty?
      end
      line = lines.find { |text| !text.empty? && text != "---" && !text.start_with?("#") }
      line ? one_line(line)[0, CARD_LIMIT] : nil
    rescue StandardError # degrade-ok: a missing or unreadable card means no card
      nil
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
