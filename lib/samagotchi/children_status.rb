# frozen_string_literal: true

require "time"
require_relative "session"
require_relative "archive_store"
require_relative "git_head"
require_relative "reply_wait"
require_relative "owner_lock"
require_relative "session_row"
require_relative "tools/delegate"
require_relative "tools/delegate_cursor"

module Samagotchi
  # Loaded on first use: this autoload keeps SessionManager and its ~80
  # files unloaded until the delegate/session path needs them.
  autoload :SessionManager, File.expand_path("session_manager", __dir__)

  # A parent's children as `/children` and the glance views show them: one
  # Child per child session, read from the files layer 1 already writes
  # (the session JSON, its output/ replies, the parent's delegates.json).
  # Nothing here runs git or a subprocess.
  module ChildrenStatus
    # One child of a session.
    # @!attribute state [String] waiting, running, failed, stopped, done or
    #   idle (STATES, in the order they are decided)
    # @!attribute waiting [String, nil] what it waits for: question,
    #   approval, hook or continue
    # @!attribute delegate [Boolean] a `delegate` child; false for a fork
    # @!attribute branch [String, nil] the branch checked out in its folder
    #   (a short sha when detached); nil outside git
    # @!attribute last_reply [String, nil] the first line of its newest reply
    # @!attribute reported [Boolean] the parent was already given that reply
    #   (a delegate report or a wait); false when there is none
    Child = Data.define(:id, :short_id, :title, :state, :waiting, :live, :delegate, :cwd, :branch,
                        :last_reply, :last_reply_at, :reported, :updated_at, :archived)

    # The glance views' numbers: children running, waiting for an answer,
    # and with a reply the parent wasn't given yet.
    Counts = Data.define(:running, :waiting, :unreported) do
      def self.none = new(running: 0, waiting: 0, unreported: 0)
    end

    STATES = %w[waiting running failed stopped done idle].freeze

    module_function

    # Every child of +parent_id+, newest first: delegates and forks (a fork
    # is delegate: false), archived ones only with +include_archived+. Scans
    # every session (SessionManager.children_of): for on-demand use.
    # @param snapshot [SessionManager::Snapshot, nil] this stretch's
    #   snapshot (a walk over many parents); nil lists
    # @return [Array<Child>]
    def of(parent_id, state_dir:, include_archived: false, snapshot: nil)
      cursors = Tools::DelegateCursors.read(parent_id, state_dir: state_dir)
      SessionManager.children_of(parent_id, state_dir: state_dir, snapshot: snapshot).filter_map do |row|
        next if row.archived && !include_archived

        session = load(row.id, state_dir: state_dir)
        session && child(session, row, cursors, state_dir: state_dir)
      end
    end

    # The children +ids+ of +parent_id+, in that order, each read by its id
    # (no scan): what a continue says of the delegates it moves.
    # @return [Array<Child>]
    def named(parent_id, ids, state_dir:)
      cursors = Tools::DelegateCursors.read(parent_id, state_dir: state_dir)
      budgets = SessionRow.budgets
      ids.filter_map do |id|
        session = load(id, state_dir: state_dir)
        session && read_child(session, cursors, budgets, state_dir: state_dir)
      end
    end

    # The cheap path for the glance views: only the children in the
    # parent's delegates.json (one Session.load and a SessionRow each, no
    # scan). Its keys can also name a fork the model passed to delegate
    # session: or a deleted child: only live delegates of this parent count,
    # archived ones don't.
    # @return [Counts]
    def counts(parent_id, state_dir:)
      cursors = Tools::DelegateCursors.read(parent_id, state_dir: state_dir)
      budgets = SessionRow.budgets
      children = cursors.keys.filter_map do |id|
        session = load(id, state_dir: state_dir)
        next unless session&.delegate? && session.parent_id == parent_id
        next if ArchiveStore.archived?(Session.session_dir(id, state_dir: state_dir))

        read_child(session, cursors, budgets, state_dir: state_dir)
      end
      Counts.new(running: children.count { |c| c.state == "running" },
                 waiting: children.count { |c| c.state == "waiting" },
                 unreported: children.count { |c| c.last_reply && !c.reported })
    end

    # #child with its row built here, from its folder.
    def read_child(session, cursors, budgets, state_dir:)
      dir = Session.session_dir(session.id, state_dir: state_dir)
      row = SessionRow.build(session, session_dir: dir, owner: OwnerLock.owner(dir), budgets: budgets)
      child(session, row, cursors, state_dir: state_dir)
    end
    private_class_method :read_child

    # @param row [SessionRow] the child's row
    # @param cursors [Hash] the parent's delegates.json
    def child(session, row, cursors, state_dir:)
      reply = ReplyWait.newest_reply(session.id, state_dir: state_dir)
      cursor = Tools::DelegateCursors.get_from(cursors, session.id)
      Child.new(id: session.id, short_id: session.id[0, 8], title: (session.title || row.preview).to_s,
                state: state_of(session, row, reply), waiting: row.waiting, live: !!row.live,
                delegate: session.delegate?, cwd: session.working_directory, branch: GitHead.branch(session.working_directory),
                last_reply: reply && first_line(session.id, reply, state_dir: state_dir),
                last_reply_at: reply && reply_time(reply), reported: !reply.nil? && reported?(session, cursor, reply),
                updated_at: session.updated_at, archived: !!row.archived)
    end
    private_class_method :child

    # A reply the parent was given; a Verify fresh child's always counts
    # (its verdict goes to the parent's card, never a report).
    def reported?(session, cursor, reply) = !session.verify_fresh.nil? || cursor.reply_file == reply
    private_class_method :reported?

    def state_of(session, row, reply)
      return "waiting" if row.waiting
      return "running" if row.running_or_starting?
      return "stopped" if session.status == Session::STATUS_STOPPED

      outcome = session.last_turn&.outcome
      return "failed" if session.status == Session::STATUS_ERROR || outcome == "failed"
      return "done" if outcome == "completed" && reply

      "idle"
    end
    private_class_method :state_of

    def first_line(id, file, state_dir:)
      text = File.read(File.join(ReplyWait.reply_dir(id, state_dir: state_dir), file), 4096)
      text.each_line.map(&:strip).find { |line| !line.empty? }.to_s
    rescue SystemCallError
      nil
    end
    private_class_method :first_line

    # Reply files are named by the local time they were written
    # (SessionInbox.write_output, %Y%m%d%H%M%S then nanoseconds).
    # @return [Time, nil] nil for a name that isn't one
    def reply_time(file)
      Time.strptime(File.basename(file, ".txt")[0, 14], "%Y%m%d%H%M%S")
    rescue ArgumentError, TypeError
      nil
    end
    private_class_method :reply_time

    def load(id, state_dir:)
      return nil unless Session.exist?(id, state_dir: state_dir)

      Session.load(id, state_dir: state_dir)
    rescue ArgumentError
      nil
    end
    private_class_method :load
  end
end
