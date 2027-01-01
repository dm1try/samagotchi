# frozen_string_literal: true

require "json"
require_relative "session_paths"
require_relative "session"

module Samagotchi
  # As session.rb has them: loaded on first use.
  autoload :SessionMessages, File.expand_path("session_messages", __dir__)
  autoload :ArchiveStore, File.expand_path("archive_store", __dir__)

  # The saved sessions as the lists read them: Session.list and
  # .summary_from_file (each file without its messages), which call here.
  # Loaded on the first listing (session.rb's autoload), not with Session:
  # keeps the bundle test kit's load budget (spec/samagotchi/testing/sandbox_spec.rb).
  module SessionListing
    module_function

    # Return all saved sessions sorted by updated_at desc by default (newest first).
    # Supports sort: created_at|updated_at and order: asc|desc.
    # +project_root+ keeps only that project's sessions (Session#project_root),
    # before offset/limit so pages count within the project.
    # Archived sessions (ArchiveStore) are left out unless +include_archived+;
    # everything built on .list follows (the lists, the summaries, the
    # retention prune, which then neither deletes nor counts them).
    # +changed_since+ (a Time) skips a file whose mtime is not newer before
    # it is parsed (an incremental reader's listing: SessionStats.summaries).
    def list(state_dir: Session.default_state_dir, sort: "updated_at", order: "desc", limit: nil, offset: 0,
             project_root: nil, include_archived: false, changed_since: nil)
      return [] unless Dir.exist?(state_dir)

      sort_key = Session::SORT_KEYS.include?(sort.to_s) ? sort.to_s : "updated_at"
      sort_order = Session::SORT_ORDERS.include?(order.to_s) ? order.to_s : "desc"

      paths = Dir.glob(File.join(state_dir, "*#{SessionPaths::FILE_EXT}"))
      paths = paths.select { |path| changed_after?(path, changed_since) } if changed_since
      archived = Hash.new { |known, id| known[id] = ArchiveStore.archived?(Session.session_dir(id, state_dir: state_dir)) }
      # An archived session's file is left unread, known by its name (its id);
      # a file whose name isn't an id is read, and judged by the id inside.
      paths = paths.reject { |path| Session.valid_id?(id = File.basename(path, SessionPaths::FILE_EXT)) && archived[id] } unless include_archived
      sessions = paths.filter_map { |path| Session.summary_from_file(path) }
      sessions.each { |s| s.archived = archived[s.id] }
      sessions.reject!(&:archived) unless include_archived
      if project_root
        roots = {}
        sessions.select! { |s| s.project_root(cache: roots) == project_root }
      end

      sorted = sessions.sort_by { |s| Session.sort_time(sort_key == "created_at" ? s.created_at : s.updated_at) }
      sorted.reverse! if sort_order == "desc"
      # Apply offset/limit if given
      off = offset.to_i
      sorted = sorted.drop(off) if off.positive?
      if limit && limit.to_i.positive?
        sorted = sorted.first(limit.to_i)
      end
      sorted
    end

    # Whether +path+ was written after +time+ (a file gone since the glob: no).
    def changed_after?(path, time)
      File.mtime(path) > time
    rescue SystemCallError
      false
    end

    # One session file as .list reads it: the session without its messages
    # (the list is lightweight; #save raises LoadedWithoutMessages). The
    # session hub reads files the same way, so both agree on which files
    # count. A file whose messages file doesn't hold what it commits (short,
    # gone after one fresh read, a log this chi can't read: Generation#check)
    # is a broken row: its own fields, #damaged the words a full load's
    # "Session file corrupted" gives.
    # @return [Session, nil] nil for a file that doesn't parse, misses a
    #   required field, or is gone
    def summary_from_file(path)
      read = nil
      session = SessionMessages.parse(path) do |data|
        read = data
        # An id that isn't one (hand-edited, or not ours) would be a path.
        Session.from_file(data, path: path, messages: false) if data.is_a?(Hash) && Session.valid_id?(data["id"])
      end
      summarized(session, path)
    rescue SessionMessages::Corrupt => e
      broken(read, path, e.message)
    rescue JSON::ParserError, KeyError, SystemCallError
      nil
    end

    # The broken row of +data+ (the parse the check failed on), or nil.
    def broken(data, path, words)
      return nil unless data.is_a?(Hash) && Session.valid_id?(data["id"])

      session = Session.from_h(data, messages: false)
      session.messages_store = SessionMessages::Store.new(left_out: true)
      session.damaged = words
      summarized(session, path)
    rescue JSON::ParserError, KeyError, SystemCallError
      nil
    end

    # +session+ as read from +path+: persisted, the stop marker and a
    # parent override applied.
    def summarized(session, path)
      return nil unless session

      session.persisted!
      session.loaded_status = session.status
      session.status = Session::STATUS_STOPPED if Session.stopped_marker?(session.id, state_dir: File.dirname(path))
      session.parent_id = Session.parent_override(session.id, state_dir: File.dirname(path)) || session.parent_id
      session
    end
    private_class_method :changed_after?, :broken, :summarized
  end
end
