# frozen_string_literal: true

require_relative "../worker_presence"

module Samagotchi
  class SessionManager
    # D7, the rule a user's delete applies to every session's delegates
    # (SessionChain::Delete.link_plan and .chain_plan): a
    # delegate is running when a worker owns it or is being started for it
    # (a one-turn chi run too, which can't be stopped from here). A saved
    # status running with no worker is a crashed run: it goes. A running one
    # is left with its whole subtree; every other node under the session (no
    # running node between it and the session) is deleted.
    #
    # One listing per plan: the sessions are read once (a
    # SessionManager.snapshot's fleet, archived ones and test runs too, no
    # rows) and the tree is walked in memory. A caller passes its stretch's
    # +snapshot+ to reuse it across plans.
    class DelegateRule
      # What the rule does with a session's delegates: +delete+ (deepest
      # first, before the session) and +leave+ (running, with their whole
      # subtrees: they go on without a parent, their files untouched).
      Plan = Data.define(:delete, :leave)

      # @param except [Array<String>] the session's children left out with
      #   their subtrees (the ones a chain link's undo gives back)
      # @return [Plan]
      def plan(id, state_dir:, except: [], snapshot: nil)
        fleet = (snapshot || SessionManager.snapshot(state_dir: state_dir)).fleet
        delete = []
        leave = []
        queue = [id]
        until queue.empty?
          fleet.children_ids(queue.shift).each do |child|
            next if child == id || except.include?(child) || delete.include?(child) || leave.include?(child)

            if running?(child, state_dir)
              leave.concat([child, *fleet.descendant_ids(child)] - leave)
            else
              delete << child
              queue << child
            end
          end
        end
        Plan.new(delete: delete.reverse, leave: leave)
      end

      # Whether the rule counts +id+ as running: a worker owns it or is being
      # started for it. The delete sheet's preview reads it per left node.
      def running?(id, state_dir)
        presence = WorkerPresence.read(id, state_dir: state_dir,
                                           owner: OwnerLock.for_session(id, state_dir: state_dir))
        presence.owned? || presence.starting?
      end
    end

    # The one DelegateRule every user's delete uses.
    DELEGATES = DelegateRule.new.freeze
  end
end
