# frozen_string_literal: true

require_relative "fleet"

module Samagotchi
  class SessionManager
    # One listing of every session (archived ones and test runs too, newest
    # first by updated_at: children come newest first), made once by
    # SessionManager.snapshot after an interrupted continue's repair, and
    # every view an operation's stretch asks of it: #fleet (the subtree
    # questions), #links (the chain walks), #session, #listed. A view lists
    # nothing; each is built on its first question, once.
    #
    # Freshness, the one rule (every caller's "this stretch's snapshot"): an
    # operation holds one only within a stretch with no lock taken, no wait
    # and no write since it was made, and makes a fresh one after any of
    # them (a continue's and a delete's transition locks, the recap wait,
    # each try of a last:<id> continue; the first one may take the one chi
    # send's model check resolved over just before, SessionContinue.first_look,
    # when no wait came between: no images to ask about). Two exceptions, documented where
    # they are used: a continue's archive right after its intent write (the
    # intent is no session file), and a delete's late locks
    # (SessionChain::Delete.link and .chain): the plan made from the
    # snapshot taken under the first locks runs under the ids it added,
    # though taking those may wait; it is not planned again after that
    # wait. Never kept in a long-lived object, a global or a class
    # accessor, never cached across calls.
    #
    # Facts (SessionChain::Links, Successor, SessionChain, SessionProtection,
    # Schedules) take one as +snapshot:+ and never make one: without it they
    # list for themselves, as they always did. The subtree helpers
    # (SessionManager.children_of, .descendant_ids, DelegateRule#plan,
    # ChildMove.plan, SessionContinue.open_children) make one when given nil,
    # as .fleet did before.
    #
    # #session and #listed are the read API for later callers (a web-hub-fed
    # snapshot, the resolve SendCommand and the web share): no lib caller
    # asks them yet, kept on purpose.
    class Snapshot
      # @return [Array<Session>] Session.list's summaries, updated_at desc
      attr_reader :sessions

      # @param sessions [Array<Session>] Session.list's, include_archived, newest first
      # @param row [#call] a Session to its SessionRow (Fleet's)
      # @param links [#call] the sessions to a chain walker (SessionChain::Links over them)
      def initialize(sessions, row:, links:)
        @sessions = sessions.dup.freeze
        @row = row
        @links_of = links
      end

      # The subtree questions over this listing (Fleet).
      def fleet = @fleet ||= Fleet.new(@sessions, row: @row)

      # The chain walks over this listing (SessionChain::Links, given it).
      def links = @links ||= @links_of.call(@sessions)

      # The listed session +id+ (a summary), or nil.
      def session(id) = (@by_id ||= @sessions.to_h { |s| [s.id, s] })[id]

      # The sessions not archived, in this listing's order (Session.list's default).
      def listed = @listed ||= @sessions.reject(&:archived).freeze
    end
  end
end
