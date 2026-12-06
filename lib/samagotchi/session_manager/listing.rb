# frozen_string_literal: true

require_relative "../session"
require_relative "../session_inbox"
require_relative "../session_row"
require_relative "../worker_link"
require_relative "../session_chain/links"
require_relative "fleet"
require_relative "snapshot"

module Samagotchi
  class SessionManager
    # Listing: read-only queries over the saved sessions (the lists, their
    # summary rows, a parent's delegates, a session's replies). Calls the
    # facade's session_owner. Meant to be loaded through samagotchi/session_manager.
    module ListingPart
      # List all sessions, reading status from persisted session.json files.
      # +project_root+: only that project's sessions (nil: every session).
      # +include_archived+: archived sessions too (Session#archived says which).
      def list_sessions(state_dir: nil, sort: "updated_at", order: "desc", limit: nil, offset: 0, project_root: nil,
                        include_archived: false)
        sd = state_dir || Session.default_state_dir
        SessionContinue.repair_interrupted(state_dir: sd)
        Session.list(state_dir: sd, sort: sort, order: order, limit: limit,
                     offset: offset, project_root: project_root, include_archived: include_archived)
      end

      # Short summaries of sessions, newest first: the picker behind
      # `chi sessions list --live --format json|tsv` (chi note from a script)
      # and the agent's list_sessions tool; both pass the current project as
      # +project_root+ unless asked for every project.
      # @param live [Boolean] only sessions a worker owns now (WorkerLink's
      #   worker_owned?: the owner lock, not the saved status, which a dead
      #   worker leaves at "running"); a session a one-shot (or an older
      #   chi's REPL) owns is left out: it can't take notes
      # @param cwd [String, nil] only sessions in this folder or below it
      # @param project_root [String, nil] only this project's sessions
      #   (Session#project_root)
      # @param limit [Integer, nil] taken after the filters
      # @param include_tests [Boolean] false leaves out test runs
      # @param exclude [String, nil] a session id to leave out (the asker)
      # @param include_archived [Boolean] archived sessions too
      # @return [Array<SessionRow>] see SessionRow for the fields
      def session_rows(live: false, cwd: nil, limit: nil, include_tests: true, exclude: nil, state_dir: nil,
                       project_root: nil, include_archived: false, sort: nil, order: nil, exclude_delegates: false)
        sd = state_dir || Session.default_state_dir
        SessionContinue.repair_interrupted(state_dir: sd)
        root = cwd && folder_path(cwd)
        roots = {}
        # One registry per listing, built only when a row has a saved context
        # to count: its session's llm_context budget is what ctx_pct counts
        # against (SessionMetrics.saved_context_pct).
        budgets = SessionRow.budgets
        rows = Session.list(state_dir: sd, sort: sort || "updated_at", order: order || "desc", project_root: project_root,
                            include_archived: include_archived).lazy
                      .reject { |s| (!include_tests && s.test_run) || s.id == exclude }
                      .reject { |s| exclude_delegates && (s.delegate? || s.scratch) }
                      .select { |s| root.nil? || in_folder?(s.working_directory, root) }
                      .filter_map { |s| session_row(s, sd, roots: roots, budgets: budgets, live: live) }
        (limit ? rows.first(limit) : rows.to_a)
      end

      # One session's row as .session_rows builds it (owner lock, worker
      # link, SessionRow.build); nil when +live+ and no worker owns it.
      private def session_row(session, state_dir, roots:, budgets:, live: false)
        dir = Session.session_dir(session.id, state_dir: state_dir)
        owner = session_owner(session.id, state_dir: state_dir)
        link = WorkerLink.resolve(dir, unlink: false, owner: owner)
        return if live && !link.worker_owned?

        SessionRow.build(session, session_dir: dir, owner: owner, link: link, roots: roots, budgets: budgets)
      end

      # .session_rows as the summaries route's hashes (SessionRow#to_summary_h,
      # its 28 keys in order): chi web's GET /api/sessions/summaries.
      # @return [Array<Hash>]
      def session_summaries(**filters) = session_rows(**filters).map(&:to_summary_h)

      # Every session's row, archived ones and test runs too, unfiltered.
      # A question about one session's subtree takes a .snapshot's fleet
      # instead (no row for the sessions outside it).
      # @return [Array<SessionRow>]
      def fleet_rows(state_dir: nil) = session_rows(state_dir: state_dir, include_tests: true, include_archived: true)

      # One listing of every session, archived ones and test runs too, newest
      # first, after an interrupted continue's repair: the one an operation's
      # stretch asks every question of (Snapshot: its freshness rule, its
      # views). Its fleet builds rows as .session_rows does; its links walk
      # the chains over the same listing.
      # @return [Snapshot]
      def snapshot(state_dir: nil)
        sd = state_dir || Session.default_state_dir
        SessionContinue.repair_interrupted(state_dir: sd)
        roots = {}
        budgets = SessionRow.budgets
        Snapshot.new(Session.list(state_dir: sd, sort: "updated_at", order: "desc", include_archived: true),
                     row: ->(session) { session_row(session, sd, roots: roots, budgets: budgets) },
                     links: ->(sessions) { SessionChain::Links.new(state_dir: sd, sessions: sessions) })
      end

      # A fresh .snapshot's fleet: the subtree questions (.children_of,
      # .descendant_ids, DelegateRule, ChildMove) of a caller with no
      # snapshot of its own.
      # @return [Fleet]
      def fleet(state_dir: nil) = snapshot(state_dir: state_dir).fleet

      # The sessions delegated by +parent_id+ (the `delegate` tool), newest
      # first, as .session_rows. A running one (busy) counts against
      # session.max_children. Archived ones too.
      # @param snapshot [Snapshot, nil] this stretch's snapshot (nil: lists
      #   the summaries and builds rows only for the children; DelegateRelay
      #   polls this every 2 s)
      # @return [Array<SessionRow>]
      def children_of(parent_id, state_dir: nil, snapshot: nil)
        return [] if parent_id.to_s.empty?

        (snapshot&.fleet || fleet(state_dir: state_dir)).children(parent_id)
      end

      # Children, their children, …: a delegated session doesn't delegate
      # further today, a plugin's fork may. The walk doesn't enter +except+.
      # One listing (no rows) for the whole walk: +snapshot+'s, this
      # stretch's, else a fresh one; a session made while it walks is not seen.
      def descendant_ids(id, state_dir, except: [], snapshot: nil)
        (snapshot&.fleet || fleet(state_dir: state_dir)).descendant_ids(id, except: except)
      end

      private def folder_path(path)
        File.realpath(path)
      rescue SystemCallError
        File.expand_path(path)
      end

      private def in_folder?(dir, root)
        dir = dir.to_s.chomp("/")
        root = root.chomp("/")
        dir == root || dir.start_with?("#{root}/")
      end

      # Read any new output files from a session directory.
      # Optionally filters to only files newer than `since_time`.
      def read_responses(session_id, since_time: nil, state_dir: nil)
        SessionInbox.read_outputs(Session.session_dir(session_id, state_dir: state_dir || Session.default_state_dir),
                                  since_time: since_time)
      end

      def stopped_on_disk?(session_id, state_dir:)
        Session.load(session_id, state_dir: state_dir).status == Session::STATUS_STOPPED
      rescue ArgumentError
        false
      end
    end

    extend ListingPart
  end
end
