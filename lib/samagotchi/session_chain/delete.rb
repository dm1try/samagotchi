# frozen_string_literal: true

require "digest"
require "json"
require_relative "links"
require_relative "successor"
require_relative "../archive_store"
require_relative "../child_move"
require_relative "../continued_from"
require_relative "../note_move"
require_relative "../owner_lock"
require_relative "../session"
require_relative "../session_protection"
require_relative "../session_transition"
require_relative "../starting_marker"
require_relative "../worker_presence"

module Samagotchi
  # Loaded on first use: session_manager loads this file from its delete
  # (a require cycle otherwise), and session_continue requires session_manager.
  autoload :SessionManager, File.expand_path("../session_manager", __dir__)
  autoload :SessionContinue, File.expand_path("../session_continue", __dir__)

  module SessionChain
    # A user's delete of a session (the CLI, the web, the TUI's /exit
    # --delete: SessionManager.delete_session's revive_previous: and
    # refuse_continuing:), a link of a chain or a session in no chain alike
    # (a link with nothing before it to undo), and of the whole chain
    # (.chain: SessionManager.delete_chain). The scratch cleanup, the
    # empty-session discard, the failed-continue rollback, the prune and
    # retention never come here (SessionManager.delete_resolved and
    # remove_files): they take no delegates.
    #
    # - The chain's newest link (not archived itself, its previous link
    #   archived, nobody continuing it) is undone (D2/D5): the delegates its
    #   continue moved go back to the previous link, with the notes waiting
    #   in it, and the previous link and what the continue archived with it
    #   come back to the lists (ContinuedFrom's record; without one, the
    #   previous link alone). The previous link is not started.
    # - Any other link (a middle one splits the chain) is deleted alone.
    # - Either way the link's own delegates follow SessionManager::DELEGATES
    #   (D7).
    module Delete
      # How long a delete waits for the transition locks of the sessions it
      # takes (SessionTransition.exclusive, kind :delete): a send's shared
      # hold is short, a continue's is not waited out (DeleteRefused.held).
      LOCK_WAIT = 10

      module_function

      # What deleting the link +id+ alone does, read from one listing: the
      # one plan the delete runs (.link) and the web's sheet shows (.preview).
      # +previous+: the link whose continue is undone (D2/D5), nil when
      # none is; +revive+: what comes back to the lists; +moved+: the
      # delegates that go back to it; +delegates+: SessionManager::DELEGATES'
      # Plan for the rest of its delegates; +notes+: the waiting notes that go back.
      LinkPlan = Data.define(:id, :previous, :revive, :moved, :delegates, :notes)

      # @param undo [Boolean] the caller undoes a newest link's continue
      #   (revive_previous)
      # @param snapshot [SessionManager::Snapshot] this stretch's: its links
      #   and its fleet are the plan's one listing
      # @return [LinkPlan]
      def link_plan(id, state_dir:, snapshot:, undo: true)
        links = snapshot.links
        previous = links.continues(id)
        previous = nil unless undo && previous && revivable?(id, previous, links)
        moved = previous ? moved_ids(id, previous, state_dir, snapshot: snapshot) : []
        LinkPlan.new(id: id, previous: previous, revive: previous ? revive_ids(id, previous, state_dir) : [],
                     moved: moved, delegates: SessionManager::DELEGATES.plan(id, state_dir: state_dir, except: moved,
                                                                                 snapshot: snapshot),
                     notes: previous ? NoteMove.returnable(from: id, moved: [], state_dir: state_dir).size : 0)
      end

      # What deleting every link of +id+'s chain does: the links on its
      # branch (root to end, past a gap only the part after it), each
      # link's SessionManager::DELEGATES plan, and whether a gap cut earlier links off.
      ChainPlan = Data.define(:id, :links, :delegates, :cut_off)

      # @param snapshot [SessionManager::Snapshot] this stretch's: the chain's
      #   walk and every link's plan
      # @return [ChainPlan]
      def chain_plan(id, state_dir:, snapshot:)
        links = snapshot.links
        ids = links.live_links(id)
        ChainPlan.new(id: id, links: ids,
                      delegates: ids.to_h { |link| [link, SessionManager::DELEGATES.plan(link, state_dir: state_dir, snapshot: snapshot)] },
                      cut_off: links.gone?(links.chain(id).first))
      end

      # The ids each delete choice shows, encoded as stable, sorted sets.
      def digest(plan)
        canonical = case plan
                    when LinkPlan
                      [[plan.id], [plan.previous].compact, plan.revive, plan.moved,
                       plan.delegates.delete, plan.delegates.leave].map(&:sort)
                    when ChainPlan
                      [plan.links.sort, *plan.delegates.sort.map do |link, delegates|
                        [link, delegates.delete.sort, delegates.leave.sort]
                      end]
                    else
                      raise ArgumentError, "unknown delete plan: #{plan.class}"
                    end
        Digest::SHA256.hexdigest(JSON.generate(canonical))[0, 16]
      end

      # Whether +id+ is in a chain of 2 or more links that still exist (D1):
      # a link alone past a gap (its predecessor deleted) is no chain (the
      # preview's chained: false, the sheet's one choice).
      def chained?(id, links) = links.live_links(id).size > 1

      # Delete the link +id+ (a full id with a file or a folder; a session
      # in no chain is a link with no previous one) under the exclusive
      # transition locks (kind :delete) of it, the previous link when it
      # would come back and the delegates that go with it, taken in sorted
      # order before anything (the stop included) and held to the end: no
      # continue of either starts meanwhile, and an arrival is refused as
      # "being deleted". The plan is made again under them, from a fresh
      # snapshot; an id it adds (late) is taken then, within the same
      # LOCK_WAIT. check_link! is given no snapshot (it runs after the late
      # locks: its protection fact lists for itself, only with a schedule).
      # @return [Hash] {id:, removed:, stopped:, unarchived:, moved_back:,
      #   deleted: (its delegates deleted and it), left_running:}
      # @raise [SessionManager::DeleteRefused] :continuing or
      #   :transition_held (a lock not free within LOCK_WAIT:
      #   DeleteRefused.held), :scheduled, :delegate_unmovable,
      #   :worker_running, :still_stopping, :migrating
      # @raise [SessionManager::OwnedByTUI]
      # @raise [Session::NotFound] it went while the delete waited
      # @param running_tasks [SessionManager::RunningTasks::Policy] for the
      #   link and the delegates that go with it (check_link!, then each
      #   one's removal under its lock)
      def link(id, state_dir:, stop:, wait:, revive_previous:, expect: nil,
               running_tasks: SessionManager::RunningTasks::Policy::IGNORE)
        ends_at = monotonic + LOCK_WAIT
        # This stretch's snapshot, until the locks.
        before = SessionManager.snapshot(state_dir: state_dir)
        following = before.links.next_of(id)
        first = link_plan(id, state_dir: state_dir, snapshot: before, undo: revive_previous)
        under_locks(plan_ids(first), state_dir, ends_at) do
          raise Session::NotFound, id unless on_disk?(id, state_dir)

          # The locks taken: a fresh one.
          locked = SessionManager.snapshot(state_dir: state_dir)
          # Continued while the delete waited: it is no longer the link the
          # caller meant (a newest link would now be a middle one).
          if following.nil? && (successor = locked.links.next_of(id))
            raise SessionManager::DeleteRefused.new(id, :continuing, message: SessionChain::Continued.new(id, successor).message)
          end

          plan = link_plan(id, state_dir: state_dir, snapshot: locked, undo: revive_previous)
          # The late locks' wait keeps this plan (SessionManager::Snapshot's exception).
          under_locks(plan_ids(plan), state_dir, ends_at) do
            delete_link(plan, state_dir: state_dir, stop: stop, wait: wait, expect: expect, running_tasks: running_tasks)
          end
        end
      end

      # The sessions a plan takes or brings back: their transition locks.
      def plan_ids(plan)
        case plan
        when LinkPlan then [plan.id, plan.previous, *plan.delegates.delete].compact
        else [*plan.links, *plan.delegates.values.flat_map(&:delete)]
        end
      end

      # The block under the exclusive transition locks (kind :delete) of
      # +ids+ still on disk (a gone one's folder is never made again),
      # tried until +ends_at+ (monotonic); ids this thread holds pass
      # through, so a nested call takes only the late ones.
      # @raise [SessionManager::DeleteRefused] a lock not free in time (DeleteRefused.held)
      def under_locks(ids, state_dir, ends_at, &)
        ids = ids.select { |sid| on_disk?(sid, state_dir) }
        refuse_continuing_now!(ids, state_dir)
        SessionTransition.exclusive(ids, kind: :delete, state_dir: state_dir, deadline: [ends_at - monotonic, 0].max, &)
      rescue SessionTransition::Busy => e
        raise SessionManager::DeleteRefused.held(e)
      end

      # A continue holding one of +ids+ now refuses at once, as before the
      # exclusive hold (:continuing, DeleteRefused.held): its end would change
      # what the delete takes. Ids this thread holds are its own.
      def refuse_continuing_now!(ids, state_dir)
        ids.each do |sid|
          next if SessionTransition.holding?(sid, state_dir: state_dir) || !SessionTransition.held?(sid, state_dir: state_dir)

          busy = SessionTransition::Busy.held(sid, state_dir: state_dir)
          raise SessionManager::DeleteRefused.held(busy) if busy.kind == :continue
        end
      end

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # D2's conditions: +id+ is the chain's end and not archived itself,
      # and the link before it is there and archived.
      def revivable?(id, previous, links)
        !links.gone?(previous) && links.next_of(id).nil? && !links.archived?(id) && links.archived?(previous)
      end

      # The refusals a link's delete makes before anything changes (the
      # sheet's too): a schedule's target, anchor or head, on the link or a
      # delegate that would go; a moved delegate that can't go back; a
      # delegate that would go in a one-turn run; a storage migration holding
      # the link's owner lock; with REFUSE, a background task the link or such
      # a delegate started that still runs. +snapshot+: the sheet's (nil:
      # the delete's, which makes none here).
      # @raise [SessionManager::DeleteRefused, SessionManager::OwnedByTUI]
      def check_link!(plan, state_dir, running_tasks: SessionManager::RunningTasks::Policy::IGNORE, snapshot: nil)
        refuse_migrating!(plan.id, state_dir)
        # One protection read for the link and its delegates, checked in order.
        protection = SessionManager.protection_check([plan.id, *plan.delegates.delete], state_dir, snapshot: snapshot)
        protection.call(plan.id)
        refuse_unmovable!(plan.id, plan.moved, state_dir)
        precheck!(plan.delegates.delete, state_dir, protection: protection)
        SessionManager::RunningTasks.check!([*plan.delegates.delete, plan.id], state_dir: state_dir,
                                                                              policy: running_tasks) do |listing|
          SessionManager::DeleteRefused.new(plan.id, :tasks_running, tasks: listing)
        end
      end

      # A storage migration's owner lock (OwnerLock::MIGRATING, `chi sessions
      # migrate` converting the session's file) is no worker: waited out
      # (OwnerLock.settled), then refused as a migration — never as a
      # worker's, and nothing is deleted under it.
      def refuse_migrating!(id, state_dir)
        owner = OwnerLock.settled(Session.session_dir(id, state_dir: state_dir))
        raise SessionManager::DeleteRefused.new(id, :migrating) if owner&.migrating?
      end

      # Every refusal first (check_link!), then the link's worker stopped,
      # then the owner lock (kind deleting, no wait) on the link and every
      # D7 delegate that goes, and only under those locks the delegates'
      # files, then either the undo (+plan.previous+: D5) or the link's
      # files. So a refusal (a schedule on a delegate, a one-turn run, a
      # worker that took the link or a delegate after the checks) leaves
      # every session in place.
      def delete_link(plan, state_dir:, stop:, wait:, expect: nil,
                      running_tasks: SessionManager::RunningTasks::Policy::IGNORE)
        raise SessionManager::DeleteRefused.new(plan.id, :plan_changed) if !expect.nil? && expect != digest(plan)

        id = plan.id
        check_link!(plan, state_dir, running_tasks: running_tasks)
        stopped = SessionManager.release_for_delete!(id, state_dir: state_dir, stop: stop, wait: wait)
        path = Session.session_file(id, state_dir: state_dir)
        dir = Session.session_dir(id, state_dir: state_dir)
        doomed = [*plan.delegates.delete, id]
        # REFUSE lists the whole batch once under its locks, before any of it
        # goes; the removals then don't check again (a later id's refusal
        # would leave the earlier ones gone).
        each = SessionManager::RunningTasks.after_check(running_tasks)
        removed = begin
          locked(doomed, state_dir) do
            refuse_tasks!(doomed, plan.id, state_dir, running_tasks)
            remove_locked(plan.delegates.delete, state_dir, running_tasks: each)
            if plan.previous
              SessionContinue.undo_deleted_link(from: plan.previous, link: id, moved: plan.moved, state_dir: state_dir) do
                SessionManager.remove_files(id, path, dir, state_dir: state_dir, purge_runs: false, locked: true,
                                                           running_tasks: each)
              end
            else
              SessionManager.remove_files(id, path, dir, state_dir: state_dir, purge_runs: false, locked: true,
                                                         running_tasks: each)
            end
          end
        rescue SessionManager::DeleteRefused => e
          raise e unless stopped && e.reason == :tasks_running

          # The worker stopped was the link's, whichever id refused.
          raise e.with_worker_stopped(id)
        ensure
          # What went, also before a refusal part-way (as delete_links does).
          SessionManager.purge_removal_stores(doomed.reject { |sid| on_disk?(sid, state_dir) }, state_dir: state_dir)
        end
        unarchived = plan.revive.select { |sid| ArchiveStore.unarchive(sid, state_dir: state_dir) }
        { id: id, removed: removed, stopped: stopped, unarchived: unarchived, moved_back: plan.moved,
          deleted: doomed, left_running: plan.delegates.leave, **running_tasks.result_fields }
      end

      # REFUSE's last check of a batch under its locks (+ids+ all held):
      # DeleteRefused :tasks_running for +id+ before any of them goes.
      def refuse_tasks!(ids, id, state_dir, running_tasks, links: [])
        SessionManager::RunningTasks.refuse_batch!(ids, state_dir: state_dir, policy: running_tasks) do |listing|
          SessionManager::DeleteRefused.new(id, :tasks_running, tasks: listing, links: links)
        end
      end

      # The refusals of every id a batch would delete, before the first
      # goes: a schedule's target, anchor or head (the refusal names that
      # delegate), a one-turn run, id by id. The schedules are read once for
      # the batch (+protection+, a SessionManager.protection_check covering
      # +ids+, else made here, over +snapshot+ when given).
      # @raise [SessionManager::DeleteRefused, SessionManager::OwnedByTUI]
      def precheck!(ids, state_dir, protection: nil, snapshot: nil)
        return if ids.empty?

        protection ||= SessionManager.protection_check(ids, state_dir, snapshot: snapshot)
        ids.each do |sid|
          begin
            protection.call(sid)
          rescue SessionManager::DeleteRefused => e
            # Only a schedule names the delegate; any other refusal keeps its words.
            raise unless e.reason == :scheduled

            raise SessionManager::DeleteRefused.new(
              sid, :scheduled, schedule_id: e.schedule_id,
                               message: "its delegate #{sid[0, 8]} is the target of an enabled schedule; " \
                                        "cancel it with chi schedule cancel #{e.schedule_id}"
            )
          end
          raise SessionManager::OwnedByTUI, sid if OwnerLock.for_session(sid, state_dir: state_dir)&.tui?
        end
      end

      # The block under the owner lock (kind deleting, with a brief
      # probe-sized wait) of every id with a folder, the starting marker
      # read again under each, held until the block returns: a worker that
      # holds one, or a start claimed meanwhile, refuses before anything
      # goes, and none takes one midway. A storage migration's holder is
      # waited out (OwnerLock.settled) and then refused as a migration —
      # never as a worker's, and nothing goes under it.
      # @raise [SessionManager::DeleteRefused] :worker_running, :migrating
      def locked(ids, state_dir)
        locks = []
        ids.each do |sid|
          dir = Session.session_dir(sid, state_dir: state_dir)
          next unless Dir.exist?(dir)

          OwnerLock.settled(dir)
          lock = OwnerLock.acquire(dir, kind: OwnerLock::DELETING, wait: OwnerLock::PROBE_WAIT)
          if lock.nil?
            raise SessionManager::DeleteRefused.new(sid, OwnerLock.owner(dir)&.migrating? ? :migrating : :worker_running)
          end

          locks << lock
          raise SessionManager::DeleteRefused.new(sid, :worker_running) if StartingMarker.fresh?(sid, state_dir: state_dir)
        end
        yield
      ensure
        locks.each(&:release)
      end

      # +ids+' files, in order, each locked by the caller (#locked); the
      # session logs are the caller's to purge, once.
      # @return [Array<String>] the paths removed
      def remove_locked(ids, state_dir, running_tasks: SessionManager::RunningTasks::Policy::IGNORE)
        ids.flat_map do |sid|
          SessionManager.remove_files(sid, Session.session_file(sid, state_dir: state_dir), Session.session_dir(sid, state_dir: state_dir),
                                      state_dir: state_dir, purge_runs: false, locked: true, running_tasks: running_tasks)
        end
      end

      # The delegates the continue +previous+ → +id+ moved that are still
      # +id+'s: by ContinuedFrom's record (a nested undo needs it: an earlier
      # one rewrote parent.json's from), else +id+'s children whose
      # parent.json says they came from +previous+.
      # @return [Array<String>]
      def moved_ids(id, previous, state_dir, snapshot:)
        children = snapshot.fleet.children_ids(id)
        record = ContinuedFrom.read(id, state_dir: state_dir)
        return record.moved_ids & children if record&.previous_id == previous

        children.select { |child| moved_from(child, state_dir) == previous }
      end

      # What comes back to the lists: what the continue archived, else the
      # previous link alone (its archived delegates stay archived).
      def revive_ids(id, previous, state_dir)
        record = ContinuedFrom.read(id, state_dir: state_dir)
        record&.previous_id == previous ? (record.archived_ids | [previous]) : [previous]
      end

      # parent.json's +from+, nil without one.
      def moved_from(child, state_dir)
        data = JSON.parse(File.read(File.join(Session.session_dir(child, state_dir: state_dir), Session::PARENT_FILE)))
        data.is_a?(Hash) ? data["from"] : nil
      rescue JSON::ParserError, SystemCallError
        nil
      end

      # Whether the page can stop the workers of +ids+ (moved delegates that
      # can't go back): none is in a one-turn chi run, which can't be stopped
      # from here. The 409 and the preview say it.
      def stoppable?(ids, state_dir)
        ids.none? { |sid| OwnerLock.for_session(sid, state_dir: state_dir)&.tui? }
      end

      def refuse_unmovable!(id, moved, state_dir)
        stuck = moved.filter_map { |child| (why = ChildMove.unmovable(child, state_dir: state_dir)) && [child, why] }
        return if stuck.empty?

        raise SessionManager::DeleteRefused.new(id, :delegate_unmovable, ids: stuck.map(&:first),
                                                                         detail: stuck.map { |c, why| "#{c[0, 8]} #{why}" }.join("; "))
      end

      # Delete every link connected to +id+ on its branch (past a gap, only
      # the part after it is reached), newest first, each with its D7
      # delegates. Refused before anything goes when a schedule is on the
      # chain or on a delegate that would go, a link or such a delegate is in
      # a one-turn chi run, a continue of a link is under way, a link has a
      # worker (without +stop+), or a stopped link's worker outlives the
      # wait: every link is checked and stopped before the first is
      # deleted. Each link then goes under the owner locks of it and its
      # delegates (#locked); a link refused there (a worker took it after
      # the stop) leaves it and the earlier links whole, its new end back in
      # the lists as D2 says (no undo).
      # @return [Hash] {id:, deleted:, left:, left_running:, unarchived:,
      #   stopped:, cut_off:, refusal:} (cut_off: a deleted link cuts off
      #   earlier ones; refusal: the message of a part-way refusal, or nil)
      # @raise [SessionManager::DeleteRefused, SessionManager::OwnedByTUI]
      #   nothing was deleted
      # @param running_tasks [SessionManager::RunningTasks::Policy] for every
      #   link and delegate that goes: REFUSE refuses up front (check_chain!)
      #   and again under each link's locks; a stop runs link by link
      # @return also tasks_stopped:, tasks_not_stopped:, tasks_ended:
      def chain(id, state_dir:, stop:, wait:, expect: nil, running_tasks: SessionManager::RunningTasks::Policy::IGNORE)
        ends_at = monotonic + LOCK_WAIT
        first = checked_chain_plan(id, state_dir, SessionManager.snapshot(state_dir: state_dir), stop: stop, expect: expect,
                                                                                                 running_tasks: running_tasks)
        under_locks(plan_ids(first), state_dir, ends_at) do
          raise Session::NotFound, id unless Session.exist?(id, state_dir: state_dir)

          # Made and checked again under the locks, from a fresh snapshot (a
          # wait may have changed the chain); the late ids are taken within
          # the same LOCK_WAIT; their wait keeps this plan (SessionManager::Snapshot's exception).
          snapshot = SessionManager.snapshot(state_dir: state_dir)
          plan = checked_chain_plan(id, state_dir, snapshot, stop: stop, expect: expect, running_tasks: running_tasks)
          under_locks(plan_ids(plan), state_dir, ends_at) do
            # The plan's own links (read before the deletes on purpose: the
            # archive flags as they were).
            delete_chain_locked(plan, snapshot.links, state_dir, stop: stop, wait: wait, running_tasks: running_tasks)
          end
        end
      end

      # The chain's plan, its digest matched (+expect+) and every refusal
      # made (check_chain!), over +snapshot+ (this stretch's).
      def checked_chain_plan(id, state_dir, snapshot, stop:, expect:, running_tasks:)
        plan = chain_plan(id, state_dir: state_dir, snapshot: snapshot)
        raise SessionManager::DeleteRefused.new(plan.id, :plan_changed) if !expect.nil? && expect != digest(plan)

        check_chain!(plan, state_dir, stop: stop, running_tasks: running_tasks, snapshot: snapshot)
        plan
      end

      # Every link's worker stopped, then the links deleted (#delete_links),
      # under the chain's locks.
      def delete_chain_locked(plan, links, state_dir, stop:, wait:, running_tasks:)
        stopped = plan.links.select do |link|
          SessionManager.release_for_delete!(link, state_dir: state_dir, stop: stop, wait: wait)
        end
        delete_links(plan, links, state_dir, running_tasks: running_tasks)
          .merge(stopped: stopped, cut_off: plan.cut_off, **running_tasks.result_fields)
      rescue SessionManager::DeleteRefused => e
        raise e unless e.reason == :tasks_running && !stopped.to_a.empty?

        # Nothing went (a part-way refusal is in the result): say whose
        # worker was stopped, the refused link's own when it was.
        raise e.with_worker_stopped(stopped.include?(e.session_id) ? e.session_id : stopped.first)
      end

      # The refusals a chain's delete makes before anything goes (the
      # sheet's too): a schedule on the chain, a link in a one-turn run, a
      # storage migration holding a link's owner lock, without +stop+ a link
      # with a worker, then every delegate that would go (precheck!: a
      # schedule on one, a one-turn run), then with REFUSE a background task
      # any of them started that still runs. +snapshot+: the plan's (the
      # delete's or the sheet's), the chain hold's walk only (it comes before
      # any wait).
      # @raise [SessionManager::DeleteRefused, SessionManager::OwnedByTUI]
      def check_chain!(plan, state_dir, stop:, running_tasks: SessionManager::RunningTasks::Policy::IGNORE, snapshot: nil)
        SessionManager.refuse_protected!(plan.id, state_dir, chain: true, snapshot: snapshot)

        plan.links.each do |link|
          # A storage migration's holder is waited out (OwnerLock.settled),
          # then refused as a migration — never read as a running worker.
          presence = WorkerPresence.read(link, state_dir: state_dir,
                                               owner: OwnerLock.settled(Session.session_dir(link, state_dir: state_dir)))
          raise SessionManager::OwnedByTUI, link if presence.tui_owned?
          raise SessionManager::DeleteRefused.new(link, :migrating) if presence.migrating?
          raise SessionManager::DeleteRefused.new(link, :worker_running) if !stop && (presence.owned? || presence.starting?)
        end
        # No snapshot: the settle above may have waited (OwnerLock.settled,
        # per link), and a schedule's target may have moved meanwhile. The
        # protection fact lists for itself, only when a schedule exists.
        precheck!(plan.delegates.values.flat_map(&:delete), state_dir)
        doomed = [*plan.links, *plan.delegates.values.flat_map(&:delete)]
        SessionManager::RunningTasks.check!(doomed, state_dir: state_dir, policy: running_tasks) do |listing|
          SessionManager::DeleteRefused.new(plan.id, :tasks_running, tasks: listing, links: plan.links)
        end
      end

      # Each link with its delegates under their locks, newest first; a
      # refused one keeps it and every earlier link whole.
      def delete_links(plan, links, state_dir, running_tasks: SessionManager::RunningTasks::Policy::IGNORE)
        done = { id: plan.id, deleted: [], left: [], left_running: [], unarchived: [], refusal: nil }
        newest_first = plan.links.reverse
        record = nil
        newest_first.each_with_index do |link, at|
          delegates = plan.delegates.fetch(link)
          batch = [*delegates.delete, link]
          deleted_record = ContinuedFrom.read(link, state_dir: state_dir)
          begin
            locked(batch, state_dir) do
              refuse_tasks!(batch, link, state_dir, running_tasks)
              remove_locked(batch, state_dir, running_tasks: SessionManager::RunningTasks.after_check(running_tasks))
            end
          rescue SessionManager::DeleteRefused, SessionManager::OwnedByTUI, Session::NotFound => e
            raise if done[:deleted].empty?

            done[:left] = newest_first[at..].reverse
            done[:refusal] = e.message
            done[:unarchived] = revive_left_end(newest_first[at - 1], record, link, links, state_dir)
            break
          ensure
            SessionManager.purge_removal_stores(batch.reject { |sid| on_disk?(sid, state_dir) }, state_dir: state_dir)
          end
          # The record of the link just deleted, read before it went: the
          # next link's revive takes what its continue archived.
          record = deleted_record
          done[:deleted].concat(batch)
          done[:left_running].concat(delegates.leave)
        end
        done
      end

      # D2 on what a part-way refusal left: its end comes back to the lists
      # (with what the deleted successor's continue archived) unless that
      # successor was archived itself. The successor's record was read
      # before it went.
      def revive_left_end(successor, record, left_end, links, state_dir)
        return [] if links.archived?(successor) || !links.archived?(left_end)

        ids = record&.previous_id == left_end ? (record.archived_ids | [left_end]) : [left_end]
        ids.select { |sid| ArchiveStore.unarchive(sid, state_dir: state_dir) }
      end

      def on_disk?(id, state_dir)
        File.exist?(Session.session_file(id, state_dir: state_dir)) || Dir.exist?(Session.session_dir(id, state_dir: state_dir))
      end
    end
  end
end
