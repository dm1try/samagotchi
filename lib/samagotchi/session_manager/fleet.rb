# frozen_string_literal: true

module Samagotchi
  class SessionManager
    # One listing of every session (archived ones and test runs too, newest
    # first: SessionManager.fleet) for the questions about one session's
    # subtree: a continue's check, an archive's tree, a delete's plan, the
    # delete sheet. The tree is walked from the summaries alone (parent_id,
    # parent.json's override applied by Session.list); a SessionRow (owner
    # lock, worker link, SessionRow.build: the costly part) is built only for
    # the children asked for (#children), once each, as .session_rows builds
    # it. Held only within a stretch with no write and no wait, as a listing
    # is (rows carry owner, link and busy as read when built).
    class Fleet
      # @param sessions [Array<Session>] Session.list's, newest first
      # @param row [#call] a Session to its SessionRow (ListingPart's session_row)
      def initialize(sessions, row:)
        @by_parent = sessions.reject { |s| s.parent_id.to_s.empty? }.group_by { |s| s.parent_id.to_s }
        @row = row
        @rows = {}
      end

      # The ids of +parent_id+'s children, newest first.
      # @return [Array<String>]
      def children_ids(parent_id) = sessions_of(parent_id).map(&:id)

      # Their rows (SessionRow), newest first, each built once.
      # @return [Array<SessionRow>]
      def children(parent_id) = sessions_of(parent_id).map { |s| @rows[s.id] ||= @row.call(s) }

      # Children, their children, …, breadth first, newest first in each
      # level; the walk doesn't enter +except+.
      # @return [Array<String>]
      def descendant_ids(id, except: [])
        seen = [id]
        queue = [id]
        until queue.empty?
          children_ids(queue.shift).each do |child|
            next if seen.include?(child) || except.include?(child)

            seen << child
            queue << child
          end
        end
        seen.drop(1)
      end

      private def sessions_of(parent_id) = parent_id.to_s.empty? ? [] : @by_parent.fetch(parent_id.to_s, [])
    end
  end
end
