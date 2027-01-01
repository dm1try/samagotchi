# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require_relative "atomic_file"
require_relative "session"
require_relative "session_model_name"
require_relative "session_setup"
require_relative "session_inbox"
require_relative "session_chain"
require_relative "session_chain/successor"
require_relative "session_chain/carry_facts"
require_relative "session_chain/carry_text"
require_relative "objectives"
require_relative "child_move"
require_relative "children_status"
require_relative "starting_marker"
require_relative "context_move"
require_relative "note_move"
require_relative "peer_continue"
require_relative "plugin/start_lines"
require_relative "archive_store"
require_relative "continue_intent"
require_relative "continue_repair_backoff"
require_relative "session_transition"
require_relative "continued_from"
require_relative "recap_store"
require_relative "bridge_client"
require_relative "degrade"
require_relative "worker_link"
require_relative "model_profile"
require_relative "log"
require_relative "session_manager"
require_relative "session_stores"

module Samagotchi
  # The next link of a session chain: chi send --new --continues and web
  # Continue → run .run. The archive, spawn, stop and wake it builds on are
  # SessionManager's.
  module SessionContinue
    # A continue that can't happen (#run). reason: :continued
    # (another session continues it already, or a schedule's pruned
    # anchor: +ids+ names the successor, or the schedule's head), :open_children
    # (open children it can't move to the new link: on an older chi's
    # worker or open in a one-turn chi run; +ids+ names them), :folder_gone (its
    # folder isn't there) or :transition_busy (its transition lock not
    # free within LOCK_WAIT: another continue or change of it runs; its
    # words are SessionTransition::Busy's, naming the holder: +detail+) or
    # :undo_pending (a crashed continue's intent is still in its folder, its
    # repair failing on a system error and backed off: ContinueRepairBackoff;
    # +detail+ is the whole sentence, naming the error).
    class Refused < StandardError
      attr_reader :session_id, :reason, :ids

      def initialize(session_id, reason, ids: [], detail: nil)
        @session_id = session_id
        @reason = reason
        @ids = ids
        super(continue_refused_message(detail))
      end

      # @param error [String, nil] the error class the repair last failed on
      def self.undo_pending_message(session_id, error)
        cause = error ? " (#{error})" : ""
        "an earlier continue of #{session_id[0, 8]} hasn't been undone yet#{cause}; try again in a minute"
      end

      private

      def continue_refused_message(detail)
        short = @session_id[0, 8]
        case @reason
        when :continued
          "#{SessionChain::Continued.new(@session_id, @ids.first).message}; continue that one (or last:#{short})"
        when :open_children
          "#{short} has delegates still open that can't move to the next link: #{detail}; " \
          "then continue (or wait for them, stop them or archive them)"
        when :transition_busy then detail || SessionTransition::Busy.new(@session_id).message
        when :undo_pending then detail || self.class.undo_pending_message(@session_id, nil)
        else "#{short}'s folder #{detail} is gone"
        end
      end
    end

    # How long #run waits for the previous link's worker to write its
    # recap (IdleRecap's own request timeout).
    RECAP_WAIT = 30.0
    # A durable record in the previous link's folder, written before archive
    # (a send in flight reads it: ContinueIntent.in_flight).
    CONTINUE_INTENT = ContinueIntent::FILE
    # How often a last:<id> continue looks again when another continue
    # moved the chain's end while it waited for the lock, or held it past
    # its wait.
    TRIES = 3
    # How long each try of #run waits for the transition locks of the
    # previous link and the new one, after the recap: past it the continue
    # is refused :transition_busy (a last:<id> one with tries left looks
    # again, and waits again: the other continue's new link may be its end).
    LOCK_WAIT = 10.0
    # How often a last:<id> continue that found its link's worker starting
    # looks at the starting marker again (#archivable_after_start).
    START_POLL = 0.05

    # One thing a continue carries from the previous link to the new one.
    # +carry+ names the method run in spawn_session's before_spawn (once the
    # link and its chain note are saved, before its worker spawns): it takes
    # a CarryContext and returns what the step carried, kept in #run's
    # +carried+ under +name+. +undo+ maps an UNDO_PHASES phase to the method
    # (taking an UndoContext) that gives it back when the continue fails;
    # empty when there is nothing to undo (CARRY's comment says why).
    # +store+ is the SessionManager::SESSION_STATE_STORES store it carries.
    CarryStep = Data.define(:name, :store, :carry, :undo, :files)
    # What a carry step works on: the previous link (a Session), the new
    # link's id, the delegates moving (ChildMove::Plan#move).
    CarryContext = Data.define(:previous, :to, :state_dir, :move)
    # What an undo works on: the previous link's id, the failed link (nil in
    # :moved_back, which looks it up itself), the delegates the plan moved,
    # what the forward carry kept (#run's +carried+, by step name), and why
    # (ChildMove.apply's undo: :failed_continue, or :deleted_link for
    # #undo_deleted_link).
    UndoContext = Data.define(:from, :link, :state_dir, :moved, :carried, :reason) do
      def initialize(from:, link:, state_dir:, moved:, carried:, reason: :failed_continue) = super
    end

    # When a failed continue undoes each step, in time order: :moved_back
    # while the failed link's worker may still run (before
    # #discard_failed_link), :link_stopped once its worker is stopped,
    # :link_unlinked once its session file is gone (out of the chain: a note
    # to the previous link stays there), :link_deleted once its folder is
    # gone. Within a phase, the steps undo in reverse CARRY order.
    UNDO_PHASES = %i[moved_back link_stopped link_unlinked link_deleted].freeze

    # What a continue carries, in order (the forward carry runs them first
    # to last, in the new link's before_spawn). A new per-session store a
    # continue should carry is added here, with its undo.
    CARRY = [
      # Its open delegates (ChildMove): given back to the previous link
      # first, then the rings one rang the link with just before the undo.
      CarryStep.new(name: :children, store: :session_files, carry: :carry_children,
                    undo: { moved_back: :undo_move, link_stopped: :return_rings },
                    files: %w[delegates.json parent.json]),
      # Its movable context too, with a note saying what moved and stayed.
      # No undo: ContextSources.move copies (the previous link keeps its
      # sources), and the link's copies go with its delete (remove_files).
      CarryStep.new(name: :context, store: :context_sources, carry: :carry_context, undo: {}, files: ["left.json"]),
      # Its objectives: the list reads as the latest word. No undo: a note
      # written into the link only (NoteMove::CONTINUE_SOURCES: never given
      # back), which goes with its delete.
      CarryStep.new(name: :objectives, store: :session_files, carry: :carry_objectives, undo: {}, files: []),
      # A bundle's version a new worker would not load (Plugin::StartLines' file), so the new
      # link's worker says the start line too; the previous link keeps its
      # own copy. No undo: a copy, gone with the link's delete.
      CarryStep.new(name: :plugin_trials, store: :session_files, carry: :carry_plugin_trials, undo: {},
                    files: [Plugin::StartLines::FILE]),
      # The peers' pairings, copied (PeerContinue: the peer does nothing),
      # then the messages it hadn't read, as one note; the messages stay with
      # the previous link (their store rows say so). No undo: the copies are
      # in the link's mailbox folder, removed with its delete (:peer_mailbox),
      # and the note is in the link only, excluded from NoteMove's give-back;
      # the previous link's mailbox and receipts are only read. A wait for a
      # peer (PeerPresence) moves to the link, keeping when it started, so
      # it shows, pairs, cancels and times out there; a failed continue's
      # delete removes it with the link.
      # The outbox's waiting messages copy to the link as waiting; their flags move too.
      CarryStep.new(name: :peers, store: :peer_mailbox, carry: :carry_peers, undo: {},
                    files: ["link.json", "waiting/<id>.json", "peer_outbox/<peer>/",
                            "<peer>/{waiting,offered,ended}/<peer session>/<id>"]),
      # Its waiting notes last: the carry above read a pending /objectives
      # edit from them first. They keep their names, so they still sort
      # ahead of the link's own notes. A note sent to the previous link
      # from here on goes to this one (InboxDelivery::Head), and a
      # straggler is adopted by its worker (NoteMove.adoption). Given back
      # once the link is out of the chain, and again for a note an older chi
      # wrote after its folder went.
      CarryStep.new(name: :notes, store: :session_files, carry: :carry_notes,
                    undo: { link_unlinked: :give_back_notes, link_deleted: :give_back_strays }, files: [])
    ].freeze

    # The SessionManager::SESSION_STATE_STORES a continue deliberately
    # leaves with the previous link, and why: every store is in CARRY or here.
    NOT_CARRIED = SessionStores::STORES.reject(&:carried?).to_h { |store| [store.file, store.continue] }.freeze

    # The model a new link runs on (#model_for): the name to spawn it with,
    # and why it isn't the previous link's (nil when it is, or was given).
    LinkModel = Data.define(:model, :warning, :notice, :clear_thinking, :effects, :clearing_notice, :resolved_model, :typed) do
      def initialize(model:, warning: nil, notice: nil, clear_thinking: false, effects: nil, clearing_notice: nil,
                     resolved_model: nil, typed: nil)
        super
      end
    end
    # What #check! decided before anything changes: the delegates to move
    # (ChildMove::Plan), the new link's model (LinkModel) and the snapshot
    # it planned from (SessionManager::Snapshot: this stretch's).
    Checked = Data.define(:plan, :choice, :snapshot)

    # Repair an interrupted continue before showing sessions or starting
    # another continue. An active continue holds its transition lock
    # (SessionTransition), so its intent is left alone, unread: the lock is
    # tried before anything else is read, and the fleet is listed only for a
    # repair that needs the descendants (an older intent without
    # archived_ids), once per call. After a crash, an unsaved successor
    # means the previous link is unarchived. A system error in one intent's
    # repair (a full disk, a permission) is logged and backed off
    # (ContinueRepairBackoff), never raised: the next intents are still repaired.
    def self.repair_interrupted(state_dir:)
      return unless Dir.exist?(state_dir)

      paths = Dir.glob(File.join(state_dir, "*", CONTINUE_INTENT))
      ContinueRepairBackoff.keep_only(paths, state_dir)
      return if paths.empty?

      fleet = nil
      sessions = -> { fleet ||= Session.list(state_dir: state_dir, include_archived: true) }
      paths.each do |path|
        next if ContinueRepairBackoff.waiting?(path)

        repair_one(path, state_dir, sessions)
      end
    end

    private_class_method def self.repair_one(path, state_dir, sessions)
      id = File.basename(File.dirname(path))
      if Session.exist?(id, state_dir: state_dir)
        repair_intent(id, state_dir, path, sessions)
      else
        quarantine_intent(path, id, message: "session file could not be loaded")
      end
      ContinueRepairBackoff.succeeded(path)
    rescue SystemCallError => e
      ContinueRepairBackoff.failed(path, id, e)
    end

    # Start the next link of a chain: a new session that continues
    # +id_or_ref+ (Session#continues) in its folder, on its model (the name
    # it was typed as, so an alias holds) and with its own setup (SessionSetup),
    # starting with context notes from chi: where the previous link's work is
    # and what was said in it (SessionChain::CarryFacts, CarryText), read after
    # the recap wait, so a turn that finished in it counts. +model+, when given, is the
    # new link's model instead; an inherited one whose host can't run it any
    # more (gone, disabled, an alias naming another host) falls back to the
    # default with a warning (#model_for). The previous link is archived
    # first, with its finished delegates (archive_session's rules: a turn
    # running, a prompt queued or the step-limit question refuse; an idle
    # worker is stopped), so a refusal starts nothing. Its open delegates
    # (running, waiting, live, an unreported reply, at any depth below them)
    # move to the new link instead (ChildMove): their reports reach it. So
    # does its movable attached context (ContextMove).
    # Before that its live worker is asked for a recap and given up to
    # +recap_wait+ seconds to write it.
    # One continue of a session at a time (its transition lock,
    # SessionTransition, taken after the recap with the new link's, up to
    # +lock_wait+ seconds, then everything checked again): a double click
    # finds the first one's link and is refused (busy, when the first holds
    # the lock past the wait); a last:<id> one follows the chain to its new
    # end instead, waiting out of +lock_wait+ for that end's worker to start
    # (#archivable_after_start).
    # @param id_or_ref [String] an id, a prefix, or last:<id> (SessionChain.resolve)
    # @param prompt [String, nil] its first message (nil: it starts idle)
    # @param preview [String, nil] what the lists show before the first turn;
    #   by default the prompt, else the previous link's preview
    # @param client_id [String, nil] who sends +prompt+ when no person does
    #   (a schedule's chain firing: ClientId.schedule), the first turn's
    #   origin (spawn_session's client_id:)
    # @param snapshot [SessionManager::Snapshot, nil] the first try's, when
    #   the caller resolved +id_or_ref+ over one a moment before with no
    #   lock, wait or write since (chi send's model check): no second
    #   listing. Later tries, and the stretch under the lock, list afresh.
    # @return [Session] the new link (#notice_lines and #model_warning as
    #   spawn_session's, the default-model fallback's warning first;
    #   #moved_children: the delegates it took over, #moved_context: the
    #   attached context it took (ContextMove), #opener:
    #   SessionChain.opener_for the previous link)
    # @raise [ArgumentError] no such session (Session::AmbiguousId for a prefix of several)
    # @raise [Refused] continued already, delegates open that can't
    #   move, its folder is gone, or its transition lock stayed held
    #   (:transition_busy)
    # @raise [ArchiveRefused, OwnedByTUI] as archive_session
    def self.run(id_or_ref, prompt: nil, preview: nil, model: nil, state_dir: nil, recap_wait: RECAP_WAIT, archive_wait: 5,
                 client_id: nil, lock_wait: LOCK_WAIT, snapshot: nil)
      sd = state_dir || Session.default_state_dir
      last = id_or_ref.to_s.strip.start_with?(SessionChain::LAST_PREFIX)
      given = snapshot
      TRIES.times do |try|
        # Each try's own (the repair of an interrupted continue first; the
        # first try the caller's, when given): the resolve, the check and
        # the archive's first look, until the recap.
        snapshot = (given if try.zero?) || SessionManager.snapshot(state_dir: sd)
        id = SessionChain.resolve(id_or_ref, state_dir: sd, snapshot: snapshot)
        result = continue_once(id, snapshot: snapshot, follow: last && try < TRIES - 1, wait_start: last,
                                   lock_wait: lock_wait, prompt: prompt, preview: preview, model: model, state_dir: sd,
                                   recap_wait: recap_wait, archive_wait: archive_wait, client_id: client_id)
        return result unless result == :moved
      end
    end

    # +id_or_ref+ resolved as #run's first try will (SessionChain.resolve),
    # before it (chi send's model check): a last:<id> one over a snapshot,
    # returned for #run's +snapshot:+ so the chain is listed once; a plain
    # id lists nothing (the snapshot nil).
    # @return [Array(String, SessionManager::Snapshot)] the id, the snapshot or nil
    # @raise [ArgumentError] no such session, as #run
    def self.first_look(id_or_ref, state_dir: nil)
      sd = state_dir || Session.default_state_dir
      snapshot = SessionManager.snapshot(state_dir: sd) if id_or_ref.to_s.strip.start_with?(SessionChain::LAST_PREFIX)
      [SessionChain.resolve(id_or_ref, state_dir: sd, snapshot: snapshot), snapshot]
    end

    # One try of #run on the resolved +id+: the refusals known before
    # anything changes (this try's +snapshot+) and the recap, unlocked (a
    # send during the wait goes in, a delete may take the link); then, under
    # the transition locks of +id+ and the new link's reserved id (one
    # SessionTransition.exclusive, sorted, tried for +lock_wait+ seconds), a
    # fresh snapshot, everything checked again and the transition
    # (#run_locked): each delivery and undo inside it runs on this thread,
    # under the token. :moved when +follow+ (a last:<id> try with tries
    # left) finds a link after +id+, or the locks held past the wait. With +wait_start+ (a last:<id> continue, every try, the last
    # one too), +id+'s worker found starting (the other continue's new link,
    # its worker spawned a moment ago) is waited for out of this try's
    # +lock_wait+ (#archivable_after_start), the lock getting what is left.
    # Whatever way it ends, a reserved folder left with no session file
    # goes (#drop_unsaved).
    private_class_method def self.continue_once(id, snapshot:, follow:, wait_start:, lock_wait:, prompt:, preview:, model:,
                                                state_dir:, recap_wait:, archive_wait:, client_id:)
      previous = Session.load(id, state_dir: state_dir)
      # Continued already (a pruned anchor's head too, or a link saved since
      # the resolve read this snapshot): a last:<id> try moves on, not refuse.
      begin
        checked = check!(previous, state_dir, model: model, snapshot: snapshot)
      rescue Refused => e
        raise unless follow && e.reason == :continued

        return :moved
      end
      # archive_session's refusals that can be known now, before the wait.
      waited = archivable_after_start(id, state_dir, except: checked.plan.move, snapshot: checked.snapshot,
                                                     wait: wait_start ? start_wait(lock_wait) : 0)
      recap_before_archive(id, state_dir, wait: recap_wait)
      successor_id = SecureRandom.uuid
      begin
        with_lock([id, successor_id], state_dir, deadline: lock_wait && [lock_wait - waited, 0].max) do
          # A lock taken: the stretch's snapshot is a fresh one.
          locked = SessionManager.snapshot(state_dir: state_dir)
          next :moved if follow && SessionChain.next_of(id, state_dir: state_dir, snapshot: locked)

          run_locked(id, successor_id, snapshot: locked, prompt: prompt, preview: preview, model: model,
                                       state_dir: state_dir, archive_wait: archive_wait, client_id: client_id)
        end
      rescue SessionTransition::Busy => e
        return :moved if follow

        raise Refused.new(id, :transition_busy, detail: e.message)
      ensure
        drop_unsaved(id, successor_id, state_dir)
      end
    end

    # How long a last:<id> continue waits for its link's starting worker:
    # its try's +lock_wait+ (the time it gives another change to finish; a
    # continue's new link is marked starting until its worker holds it),
    # never past StartingMarker::STALE, after which the marker holds
    # nothing back anyway.
    private_class_method def self.start_wait(lock_wait)
      lock_wait ? [lock_wait, StartingMarker::STALE].min : StartingMarker::STALE
    end

    # SessionManager.archivable! for +id+; refused :starting (its worker is
    # being started: the marker is fresh, its process alive), with +wait+,
    # the marker is looked at every START_POLL s for up to +wait+ s and,
    # once it is gone, +id+ checked again. A start that outlasts the wait
    # is today's refusal, raised as it was. Any other refusal stays as is.
    # The first look walks +snapshot+ (this stretch's, check!'s); the one
    # after the wait makes its own (a started worker may have run a turn and
    # delegated meanwhile).
    # @return [Float] the seconds spent waiting (0 when there was none)
    # @raise [ArchiveRefused, OwnedByTUI] as archivable!
    private_class_method def self.archivable_after_start(id, state_dir, except:, snapshot:, wait:)
      SessionManager.archivable!(id, state_dir, except: except, snapshot: snapshot)
      0.0
    rescue SessionManager::ArchiveRefused => e
      raise unless wait.positive? && e.reason == :starting

      started = monotonic
      raise e unless BridgeClient.poll(wait, interval: START_POLL) { !StartingMarker.fresh?(id, state_dir: state_dir) }

      SessionManager.archivable!(id, state_dir, except: except)
      monotonic - started
    end

    private_class_method def self.monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # The block under the transition locks of +ids+ (sorted), tried until
    # +deadline+ seconds from now.
    # @raise [SessionTransition::Busy]
    private_class_method def self.with_lock(ids, state_dir, deadline:, &)
      SessionTransition.exclusive(ids, kind: :continue, state_dir: state_dir, deadline: deadline, &)
    end

    # A continue's folders that #with_lock made or kept and no session file
    # is in: the new link's reserved one, never saved (a refusal or failure
    # before its save; a crash's, from #repair_intent), with any note a
    # writer left there given back to +id+ first (as #give_back_strays);
    # +id+'s own, when it was deleted while the continue waited, holding only
    # the lock (SessionTransition.forget). A saved session is left alone.
    private_class_method def self.drop_unsaved(id, successor_id, state_dir)
      dir = Session.session_dir(successor_id, state_dir: state_dir)
      if Dir.exist?(dir) && !Session.exist?(successor_id, state_dir: state_dir)
        NoteMove.give_back(from: successor_id, to: id, moved: [], state_dir: state_dir) if Session.exist?(id, state_dir: state_dir)
        FileUtils.rm_rf(dir)
      end
      SessionTransition.forget(id, state_dir: state_dir)
    rescue StandardError => e
      Log.warn(:worker, "continue_cleanup_failed", sid: id, error: e.class.name, msg: e.message)
    end

    # The transition: +previous+ checked again (it may have changed, been
    # continued or deleted during the recap; a turn sent to it during the
    # wait may have delegated, they move too, or a delegate finished) over
    # +snapshot+ (the one made under the lock), the intent, the archive, the
    # new link and its carry, or the undo.
    private_class_method def self.run_locked(id, successor_id, snapshot:, prompt:, preview:, model:, state_dir:,
                                             archive_wait:, client_id:)
      previous = Session.load(id, state_dir: state_dir)
      checked = check!(previous, state_dir, model: model, snapshot: snapshot)
      plan = checked.plan
      # This stretch's snapshot: nothing was written or waited for since.
      already = [id, *SessionManager.descendant_ids(id, state_dir, except: plan.move, snapshot: checked.snapshot)].select do |sid|
        ArchiveStore.archived?(Session.session_dir(sid, state_dir: state_dir))
      end
      intent_path = continue_intent_path(id, state_dir)
      # Under the lock an intent on disk is a crashed continue's whose repair
      # failed (#repair_one): writing ours would lose its archived_ids.
      if File.exist?(intent_path)
        raise Refused.new(id, :undo_pending,
                          detail: Refused.undo_pending_message(id, ContinueRepairBackoff.error_of(intent_path)))
      end
      ContinueIntent.write(intent_path, successor_id: successor_id, previously_archived: already)
      # This stretch's snapshot still: only the intent was written since (no
      # session file). Nothing after the archive reads it.
      archive = SessionManager.archive_session(id, state_dir: state_dir, wait: archive_wait, except: plan.move,
                                                   snapshot: checked.snapshot)
      archived = archive.archived - already
      ContinueIntent.write(intent_path, successor_id: successor_id, previously_archived: already, archived_ids: archived)
      # What each CARRY step took to the new link, by name.
      carried = {}
      begin
        link = spawn_continuation(previous, prompt: prompt, preview: preview, choice: checked.choice, state_dir: state_dir,
                                  move: plan.move, archived: archived, client_id: client_id, carried: carried,
                                  session_id: successor_id)
      rescue StandardError, Interrupt
        # Nothing started: the delegates go back, what this archived goes
        # back to the lists, and a new link saved before its worker failed
        # to spawn goes (left, it would hold the chain: "continued already",
        # last: to it), its notes given back first.
        undo_failed_continue(id, state_dir, moved: plan.move, archived: archived, carried: carried) do
          discard_failed_link(id, state_dir, moved: plan.move, carried: carried)
        end
        FileUtils.rm_f(intent_path)
        raise
      else
        FileUtils.rm_f(intent_path)
        link
      end
    end

    private_class_method def self.continue_intent_path(id, state_dir)
      File.join(Session.session_dir(id, state_dir: state_dir), CONTINUE_INTENT)
    end

    # +sessions+ lists the fleet (memoized by the caller), called only for
    # an older intent's descendants. A non-system error (bad data) sets the
    # intent aside like a corrupt one, so it isn't retried every pass; a
    # SystemCallError (a full disk, a permission) is raised to #repair_one,
    # which backs it off.
    private_class_method def self.repair_intent(id, state_dir, path, sessions)
      # Not taken (a continue runs, on this thread too): its intent is left.
      SessionTransition.try_exclusive(id, kind: :repair, state_dir: state_dir) do |token|
        next unless token
        next unless File.file?(path)

        session = Session.summary_from_file(Session.session_file(id, state_dir: state_dir))
        next quarantine_intent(path, id, message: "session file could not be loaded") unless session&.id == id

        intent = ContinueIntent.read(path)
        successor_path = Session.session_file(intent.successor_id, state_dir: state_dir) if intent.successor_id
        successor = JSON.parse(File.read(successor_path)) if successor_path && File.file?(successor_path)
        unless successor.is_a?(Hash) && successor["continues"] == id
          archived = intent.archived_ids || (archived_descendants(id, sessions.call, state_dir) - intent.previously_archived)
          undo_failed_continue(id, state_dir, moved: [], archived: archived)
          # The folder the crashed continue reserved for it (its lock), when
          # it was never saved.
          drop_unsaved(id, intent.successor_id, state_dir) if intent.successor_id
        end
        FileUtils.rm_f(path)
      end
    rescue Errno::ENOENT
      nil
    rescue SystemCallError
      raise
    rescue StandardError => e
      quarantine_intent(path, id, error: e)
    end

    # A rename that fails on a system error (an unwritable folder) raises
    # to #repair_one: the intent stays, backed off.
    private_class_method def self.quarantine_intent(path, session_id, error: nil, message: nil)
      File.rename(path, "#{path}.bad")
      Log.warn(:worker, "continue_repair_failed", sid: session_id, path: path,
                                                    error: error&.class&.name || "SessionUnavailable",
                                                    msg: (message || error.message).to_s[0, 200])
    rescue Errno::ENOENT
      nil
    end

    private_class_method def self.archived_descendants(id, sessions, state_dir)
      children = sessions.group_by(&:parent_id)
      queue = [id]
      descendants = []
      until queue.empty?
        children.fetch(queue.shift, []).each do |child|
          next if descendants.include?(child.id)

          descendants << child.id
          queue << child.id
        end
      end
      [id, *descendants].select do |session_id|
        ArchiveStore.archived?(Session.session_dir(session_id, state_dir: state_dir))
      end
    end

    private_class_method def self.undo_failed_continue(id, state_dir, moved:, archived:, carried: {})
      undo_carry(:moved_back, UndoContext.new(from: id, link: nil, state_dir: state_dir, moved: moved, carried: carried))
      begin
        yield if block_given?
      ensure
        archived.each { |sid| ArchiveStore.unarchive(sid, state_dir: state_dir) }
        PeerMailbox.links(id, state_dir: state_dir).each do |link|
          next unless File.directory?(PeerOutbox.peer_dir(id, link.peer, state_dir: state_dir))

          PeerOutbox.sync_flags(id, link.peer, address: link.address, state_dir: state_dir)
        end
        wake_for_rings(id, state_dir) unless moved.empty?
      end
    end

    # The CARRY steps' undos for +phase+ (UNDO_PHASES), in reverse CARRY order.
    private_class_method def self.undo_carry(phase, ctx)
      CARRY.reverse_each do |step|
        method = step.undo[phase]
        send(method, ctx) if method
      end
    end

    # CARRY's forward steps (CarryContext).
    private_class_method def self.carry_children(ctx)
      ChildMove.apply(ctx.move, from: ctx.previous.id, to: ctx.to, state_dir: ctx.state_dir)
    end

    private_class_method def self.carry_context(ctx)
      ContextMove.call(from: ctx.previous.id, to: ctx.to, mode: :continue, state_dir: ctx.state_dir)
    end

    private_class_method def self.carry_plugin_trials(ctx)
      from = File.join(Session.session_dir(ctx.previous.id, state_dir: ctx.state_dir), Plugin::StartLines::FILE)
      return false unless File.file?(from)

      to_dir = Session.session_dir(ctx.to, state_dir: ctx.state_dir)
      FileUtils.mkdir_p(to_dir)
      FileUtils.cp(from, File.join(to_dir, Plugin::StartLines::FILE))
      true
    end

    private_class_method def self.carry_objectives(ctx)
      Objectives.carry(ctx.previous, to: ctx.to, state_dir: ctx.state_dir)
    end

    # @return [Integer] how many peer messages the link's note holds
    private_class_method def self.carry_peers(ctx)
      PeerContinue.carry(from: ctx.previous.id, to: ctx.to, state_dir: ctx.state_dir)
    end

    # @return [Array<String>] the names of the notes moved to the link
    private_class_method def self.carry_notes(ctx)
      NoteMove.move(from: ctx.previous.id, to: ctx.to, state_dir: ctx.state_dir)
    end

    # The delegates a failed #run moved, or began to (its
    # intent names them), go back to the previous link; a deleted link's
    # (#undo_deleted_link) the ones its caller names.
    private_class_method def self.undo_move(ctx)
      id = ctx.from
      state_dir = ctx.state_dir
      link = ctx.link || SessionChain.next_of(id, state_dir: state_dir) or return
      # A deleted link's caller names exactly the ones still under it.
      ids = (ctx.reason == :failed_continue && ChildMove.read_intent(link, state_dir: state_dir)&.ids) || ctx.moved
      ChildMove.apply(ids, from: link, to: id, state_dir: state_dir, undo: ctx.reason)
      ChildMove.clear_intent(link, state_dir: state_dir)
    rescue StandardError => e
      Log.warn(:worker, "continue_undo_move_failed", sid: id, error: e.class.name, msg: e.message)
    end

    # The rings a moved delegate wrote into the failed link just before the
    # undo go back to the previous link.
    private_class_method def self.return_rings(ctx)
      ChildMove.return_rings(from: ctx.link, to: ctx.from, state_dir: ctx.state_dir)
    end

    # The notes the link took (CARRY's :notes), with any sent to it meanwhile.
    private_class_method def self.give_back_notes(ctx)
      NoteMove.give_back(from: ctx.link, to: ctx.from, moved: Array(ctx.carried[:notes]), state_dir: ctx.state_dir)
    end

    # The link a failed #run saved (no other continues +id+:
    # check! made sure under the lock): its worker stopped if one
    # started, then the rings a moved delegate wrote into it just before
    # the undo go back to +id+ (CARRY's :link_stopped undos). Then its
    # session file goes first, so the link is out of the chain (a note to
    # +id+ stays there: InboxDelivery::Head) and a writer that resolved it
    # before finds it gone, then the notes it moved there go back with any
    # sent to it meanwhile (:link_unlinked: NoteMove.give_back), then the
    # link's folder goes, and one last look gives back a note an older chi
    # wrote after the delete (:link_deleted; its write_note recreates the
    # folder). A worker that outlives the stop is raised
    # (SessionManager::DeleteRefused): the link stays, and the caller hears it.
    private_class_method def self.discard_failed_link(id, state_dir, moved:, carried:)
      orphan = SessionChain.next_of(id, state_dir: state_dir) or return
      if SessionManager.refuse_tui!(orphan, state_dir: state_dir) &&
         !SessionManager.stop_session(orphan, state_dir: state_dir, wait: SessionManager::STOP_WAIT)
        raise SessionManager::DeleteRefused.new(orphan, :still_stopping)
      end

      ctx = UndoContext.new(from: id, link: orphan, state_dir: state_dir, moved: moved, carried: carried)
      unlink(ctx) { SessionManager.delete_session(orphan, state_dir: state_dir, allow_scheduled: true) }
    rescue SessionManager::DeleteRefused
      raise
    rescue StandardError => e
      Log.warn(:worker, "continue_cleanup_failed", sid: id, error: e.class.name, msg: e.message)
    end

    # The undo's phases once the link's worker is stopped, shared by a
    # failed continue (#discard_failed_link) and a deleted link
    # (#undo_deleted_link): :link_stopped, its session file goes (out of the
    # chain), :link_unlinked, the block removes the rest (neither caller
    # recurses: each passes its own removal), :link_deleted.
    private_class_method def self.unlink(ctx)
      undo_carry(:link_stopped, ctx)
      FileUtils.rm_f(Session.session_file(ctx.link, state_dir: ctx.state_dir))
      undo_carry(:link_unlinked, ctx)
      yield
      undo_carry(:link_deleted, ctx)
    end

    # Deleting +link+, the chain's newest link, undoes the continue +from+ →
    # +link+ (SessionChain::Delete, D5) once +link+'s worker is stopped:
    # +moved+ go back to +from+ (:moved_back, their note says the link was
    # deleted), then #unlink: the rings and every note waiting in +link+
    # but the continue's own go to +from+ (NoteMove.give_back, moved: []),
    # and the block removes +link+'s files. +from+ is not woken (unlike a
    # failed continue): the reports wait for its next start. Unarchiving
    # is the caller's.
    # @yieldreturn the block's value is returned
    def self.undo_deleted_link(from:, link:, moved:, state_dir:)
      ctx = UndoContext.new(from: from, link: link, state_dir: state_dir, moved: moved, carried: {}, reason: :deleted_link)
      undo_carry(:moved_back, ctx)
      removed = nil
      unlink(ctx) { removed = yield }
      removed
    end

    # A failed link's folder an older chi's note brought back after its
    # delete: the note goes back to +id+, the folder goes again.
    private_class_method def self.give_back_strays(ctx)
      orphan = ctx.link
      state_dir = ctx.state_dir
      dir = Session.session_dir(orphan, state_dir: state_dir)
      return unless Dir.exist?(dir) && !Session.exist?(orphan, state_dir: state_dir)

      NoteMove.give_back(from: orphan, to: ctx.from, moved: [], state_dir: state_dir)
      FileUtils.rm_rf(dir)
    end

    # A failed continue's previous link, back in the lists, with rings that
    # came in meanwhile: wake it for them, as the ring's own wake would have.
    private_class_method def self.wake_for_rings(id, state_dir)
      return if SessionInbox.find_ring_files(Session.session_dir(id, state_dir: state_dir)).empty?

      SessionManager.wake_for_report(id, state_dir: state_dir)
    rescue StandardError => e
      Log.warn(:worker, "continue_wake_failed", sid: id, error: e.class.name, msg: e.message)
    end

    # The new link, holding off any worker but its own while +move+ goes to
    # it (spawn_session marks it starting before its file is saved:
    # StartingMarker.fresh?).
    # @param carried [Hash] gets what each CARRY step took to it, by name
    # @param archived [Array<String>] what the archive of +previous+ hid
    #   (ContinuedFrom's record, written first in before_spawn: no crash
    #   window between the link's save and the record)
    private_class_method def self.spawn_continuation(previous, prompt:, preview:, choice:, state_dir:, move:, carried:,
                                                     session_id:, archived: [], client_id: nil)
      require_relative "model_switch_effects"
      effects = choice.effects || ModelSwitchEffects::EffectSet.new
      # Always given, also with no line: the setup below is fitted already.
      # The fallback's warning goes first, then spawn_session's own.
      notices = SessionManager::SpawnNotices.new(
        warnings: [choice.warning].compact,
        lines: SessionManager.canonical_notice_lines(retarget: choice.notice, effects: effects, clearing: choice.clearing_notice)
      )
      start = prompt.to_s.strip.empty? ? nil : prompt
      preview = previous.first_preview if preview.to_s.strip.empty? && start.nil?
      before_spawn = lambda do |link, &save_notices|
        ContinuedFrom.write(link.id, previous_id: previous.id, archived_ids: archived, moved_ids: move, state_dir: state_dir)
        # After ContinuedFrom.write and before the slower CARRY steps, so a
        # crash in one of them doesn't lose the lines.
        save_notices.call
        ctx = CarryContext.new(previous: previous, to: link.id, state_dir: state_dir, move: move)
        CARRY.each { |step| carried[step.name] = send(step.carry, ctx) }
      end
      setup = SessionSetup.of(previous)
      setup = setup.with(thinking: nil) if choice.clear_thinking
      setup = ModelSwitchEffects.apply_to_setup(setup, effects)
      link = SessionManager.spawn_session(
        prompt: start, preview: preview, title: previous.title, working_directory: previous.working_directory,
        model_name: choice.model, model_typed: choice.typed || choice.model, resolved_model_name: choice.resolved_model,
        setup: setup, review: previous.review, continues: previous.id,
        note: link_notes(previous, move: move, state_dir: state_dir),
        note_source: SessionChain::NOTE_SOURCE, state_dir: state_dir, before_spawn: before_spawn, client_id: client_id,
        notices: notices,
        # The chain's driver, nil too: an agent continuing a session it
        # doesn't drive is a visitor in the new link (not SessionSetup,
        # which a fork copies).
        session_id: session_id, driver: previous.driver
      )
      link.moved_children = move
      link.moved_context = carried[:context]
      link.opener = SessionChain.opener_for(previous)
      link
    end

    # The notes the new link starts with, as spawn_session writes them. Read
    # after the archive: the previous link's worker has left, so its file is
    # its last word, and its own notes/ still holds a carry note it never
    # took in. Logged with counts only. Never raises: a failure leaves the
    # one line that says what it continues.
    # @return [Array<Hash>] SessionInbox.write_note's text: and carried:
    private_class_method def self.link_notes(previous, move:, state_dir:)
      started = monotonic
      facts = SessionChain::CarryFacts.new(
        previous, state_dir: state_dir,
                  delegates: -> { ChildrenStatus.named(previous.id, move, state_dir: state_dir) },
                  task_lives: ->(id, root) { !SessionManager::RunningTasks.read_task(id, root: root).nil? }
      )
      notes = SessionChain::CarryText.notes(facts)
      Log.info(:worker, "continue_notes", sid: previous.id, bytes: notes.map { |note| note.text.bytesize }.join(","),
                                          files: facts.files.size, tasks: facts.tasks.size, messages: facts.owner_messages.size,
                                          ms: ((monotonic - started) * 1000).round)
      notes.map(&:to_h)
    rescue StandardError => e
      Log.warn(:worker, "continue_notes_failed", sid: previous.id, error: e.class.name, msg: e.message)
      [{ text: SessionChain::CarryText.head(previous) }]
    end

    # The model and typed name a continued link uses for an image check.
    def self.image_model(previous, model)
      choice = model_for(previous, model, effects: false)
      inherited = model.to_s.strip.empty? && choice.warning.nil?
      inherited ? [previous.model_name, previous.model_typed] : [choice.model, nil]
    end

    # The model a new link of +previous+'s chain runs on: +given+ when
    # there is one (its host checked: ModelProfile::UnknownHost as for a new
    # session), else the previous link's, as typed (so an alias holds). An
    # inherited one whose host can't run it any more (gone from config.yml,
    # disabled, an alias naming another host: UnknownHost) falls back to the
    # default, with a warning naming why. `chi send --new --continues`
    # judges images by it before #run decides the same.
    # @param previous [Session]
    # @param given [String, nil] blank: inherit
    # @return [LinkModel]
    # @raise [ModelProfile::MissingModel] a +given+ model it can't run, or
    #   a fallback with no default configured (or the default's host can't run it)
    def self.model_for(previous, given, effects: true)
      require_relative "model_switch_effects" if effects
      effect_set = nil
      unless given.to_s.strip.empty?
        checked, parsed = ModelProfile.check_host_with_ref!(ModelProfile.required_model_name(given.strip))
        ref = parsed.ref
        level = SessionModelName.alias_thinking_for_ref(given.strip, parsed)
        if effects
          effect_set = ModelSwitchEffects.for_session(previous, checked, explicit: true, probe: ref != previous.model_name,
                                                       resolved_ref: parsed, alias_level: level)
        end
        clearing = SessionModelName.thinking_cleared_note(old: previous.thinking, name: given.strip, level: level) if level && previous.thinking
        return LinkModel.new(model: checked, warning: nil, clearing_notice: clearing,
                             clear_thinking: !level.nil?, effects: effect_set, resolved_model: ref, typed: given.strip)
      end

      inherited = ModelProfile.required_model_name(SessionModelName.carry(previous, follow_retarget: true))
      begin
        checked, parsed = ModelProfile.check_host_with_ref!(inherited)
        ref = parsed.ref
        notice = "#{inherited} now means #{ref}, was #{previous.model_name}" if inherited == previous.model_typed && ref != previous.model_name
        if effects
          effect_set = ModelSwitchEffects.for_session(previous, checked, explicit: false, probe: ref != previous.model_name,
                                                       resolved_ref: parsed)
        end
        LinkModel.new(model: checked, warning: nil, notice: notice, effects: effect_set,
                      resolved_model: ref, typed: checked)
      rescue ModelProfile::UnknownHost => e
        default, default_parsed = ModelProfile.check_host_with_ref!(ModelProfile.required_model_name(nil))
        default_ref = default_parsed.ref
        if effects
          effect_set = ModelSwitchEffects.for_session(previous, default, explicit: false, probe: default_ref != previous.model_name,
                                                       resolved_ref: default_parsed)
        end
        LinkModel.new(model: default, warning: "#{inherited} can't run (#{e.message}); started on #{default}",
                      effects: effect_set, resolved_model: default_ref, typed: default)
      end
    end

    # The refusals that come before anything changes: continued already (no
    # forks in a chain), an open delegate that can't move to the new link
    # (ChildMove.plan), the folder gone (the worker would run elsewhere), a
    # given model whose host config.yml doesn't have, or an inherited one
    # that can't run with no default to fall back to (#model_for).
    # Every question over +snapshot+, this stretch's.
    # @return [Checked]
    # @raise [Refused, ModelProfile::MissingModel]
    private_class_method def self.check!(previous, state_dir, snapshot:, model: nil)
      # A schedule's pruned anchor counts as continued, by the schedule's
      # head (Successor via :anchor): continuing it would start a second
      # line beside the chain. No in-flight look: under the lock (#run_locked)
      # this continue holds it, and a stale intent names nobody.
      if (following = SessionChain::Successor.of(previous.id, state_dir: state_dir, snapshot: snapshot))
        raise Refused.new(previous.id, :continued, ids: [following.id])
      end

      # The same listing for the whole plan (every open node, each moved
      # subtree), rows built only for the subtree's children.
      plan = move_plan!(previous.id, state_dir, snapshot: snapshot)
      # The new link's model, its host checked as SessionManager.spawn_session
      # checks it: before the archive stops the previous link's worker.
      choice = model_for(previous, model)
      dir = previous.working_directory.to_s
      raise Refused.new(previous.id, :folder_gone, detail: dir) unless File.directory?(dir)

      Checked.new(plan: plan, choice: choice, snapshot: snapshot)
    end

    # A child still open below a session (#open_children); why: running,
    # waiting, live, unreported reply, or why it can't move (ChildMove).
    OpenChild = Data.define(:id, :short_id, :why)

    # The delegates a continue of +id+ moves (ChildMove.plan).
    # @return [ChildMove::Plan]
    # @raise [Refused] for open ones it can't move
    private_class_method def self.move_plan!(id, state_dir, snapshot:)
      plan = ChildMove.plan(id, open: open_children(id, state_dir, snapshot: snapshot), state_dir: state_dir,
                                snapshot: snapshot)
      return plan if plan.refuse.empty?

      raise Refused.new(id, :open_children, ids: plan.refuse.map(&:id),
                                                    detail: plan.refuse.map { |c| "#{c.short_id} (#{c.why})" }.join(", "))
    end

    # The unarchived children, at any depth (the archive's cascade), of the
    # session still running, waiting for an answer, with a live worker, or
    # (a delegate) with a reply its parent wasn't given (ChildrenStatus).
    # One listing for every node (+snapshot+, this stretch's; nil makes one).
    # @return [Array<OpenChild>]
    def self.open_children(id, state_dir, snapshot: nil)
      require_relative "children_status"
      snapshot ||= SessionManager.snapshot(state_dir: state_dir)
      nodes = [id, *SessionManager.descendant_ids(id, state_dir, snapshot: snapshot)]
      nodes.flat_map { |node| ChildrenStatus.of(node, state_dir: state_dir, snapshot: snapshot) }.uniq(&:id).filter_map do |child|
        why = if %w[waiting running].include?(child.state) then child.state
              elsif child.live then "live"
              elsif child.delegate && child.last_reply && !child.reported then "unreported reply"
              end
        why && OpenChild.new(id: child.id, short_id: child.short_id, why: why)
      end
    end

    # Ask the session's live worker for a recap now (Bridge POST /recap:
    # IdleRecap#request_now) and wait, up to +wait+ seconds, for recap.json
    # to change. A worker that is gone wrote its recap when it left; one
    # that has nothing new to say, too short a conversation, or recaps off
    # answers at once. Best effort: the continue goes on without.
    def self.recap_before_archive(id, state_dir, wait:)
      dir = Session.session_dir(id, state_dir: state_dir)
      client = WorkerLink.client(id, session_dir: dir) or return
      before = RecapStore.read(dir)
      reply = client.request_recap
      asked = reply.status == 200 && reply.json.is_a?(Hash) ? reply.json["request"] : nil
      return unless %w[started in_flight].include?(asked)

      BridgeClient.poll(wait, interval: 0.2) { RecapStore.read(dir) != before }
    rescue StandardError => e
      Log.info(:worker, "continue_recap_failed", sid: id, error: e.class.name, msg: e.message)
      nil
    end
  end
end
