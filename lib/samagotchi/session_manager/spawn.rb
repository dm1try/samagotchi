# frozen_string_literal: true

require_relative "../worker_link"
require_relative "../starting_marker"
require_relative "../degrade"
require_relative "../spawn_notice_result"
require_relative "../create_notice_result"

module Samagotchi
  class SessionManager
    SpawnNoticeResult = Samagotchi::SpawnNoticeResult

    # What a create says in the new conversation: +warnings+ (a model that
    # can't run, one its host doesn't list) are saved first, at level warn,
    # then +lines+ (the settings the model changed).
    SpawnNotices = Data.define(:warnings, :lines) do
      def initialize(warnings: [], lines: []) = super
    end

    # How long a worker's starter waits for it to take the session
    # (WorkerBoot.detach_from_spawner): the starting marker naming the
    # starter holds that long at most.
    WORKER_START_GRACE = WorkerLink::START_LIMIT

    # The starters this process spawned (their Process.detach waiters), for
    # chi web's restart to adopt (#live_spawn_pids). Decides nothing: the
    # starting marker is what holds a second spawn off.
    @starters = []
    @starters_mutex = Mutex.new

    # Spawn: deciding to start a session's worker (a new session, a resume, a
    # delegate's report waking its parent) and the starters this process
    # spawned. Calls WorkerCommandPart's spawn_options and worker_command and
    # the facade's ownership checks. Meant to be loaded through samagotchi/session_manager.
    module SpawnPart
      # Spawn a new background session that processes the given prompt (or,
      # with none, waits idle for input).
      #
      # Returns the session object with its ID. Every worker always starts its
      # per-session Bridge (the single live client transport), so external
      # clients can reach it once the sidecar is published.
      # @param parent_id [String, nil] the session that delegates this one (the
      #   `delegate` tool) or was forked from; a session field too
      # @param messages [Array<Hash>] a conversation to start from (a plugin's
      #   ctx.sessions.fork); its image refs are copied from +images_from+
      # @param images_from [String, nil] the session dir the seed's images are in
      # @param preview [String, nil] what the lists show before the first turn
      #   (the prompt's preview by default, else the seed's first user message)
      # @param title [String, nil] the session's own name (Session#title; a
      #   continue's link inherits its previous link's), saved before the
      #   worker starts: the worker owns the file from then on
      # @param setup [SessionSetup] the session's own settings (chi --memory,
      #   --mute, --llm-context; a fork and a continue copy their session's;
      #   a delegate child the memory and toolkit its delegate call named); without a toolkit the
      #   session is stored on config's toolkit.default, a delegate child on
      #   toolkit.child (Toolkit.configured)
      # @param continues [String, nil] the session this one continues (a
      #   session field; SessionContinue)
      # @param note [String, Array<Hash>, nil] a context note the session starts with
      #   (several, as SessionInbox.write_note's text: and carried:),
      #   from +note_source+: queued before its worker spawns, so its first
      #   turn sees it
      # @param review [SessionReview, nil] an older chi's review session's
      #   field, kept as it was by a continue of one (nothing reads it)
      # @param verify_fresh [VerifyFreshOrigin, nil] a Verify fresh child's
      #   requester, rules and claim (VerifyFresh.start)
      # @param before_spawn [#call, nil] (session) runs once the session and
      #   its note are saved, before its worker spawns. Its block saves the
      #   create's notices: a caller with slow steps of its own calls it
      #   ahead of them, else they are saved after before_spawn (once)
      # @param notices [SpawnNotices, nil] the caller fitted +setup+ to the
      #   model already and these are its lines (a continue, always): nothing
      #   more is computed than whether the host lists the model. nil: a named
      #   model's effects on +setup+ (ModelSwitchEffects) are worked out here
      # @param kit_bundles [#call, nil] toolkit name → the bundles it comes
      #   from, when the caller knows (a delegate's parent: Engine#kit_bundles).
      #   The session's toolkit, named or config's, brings them in, though
      #   config's bundle.on_demand lists them. nil: not known here; a kit
      #   that doesn't resolve then says which bundles are out
      # @param bundles [Array<String>] installed bundles the caller names (a
      #   delegate call's): in the session though config lists them, beside
      #   its toolkit's; not read with a +setup+ that has its own bundles_out
      # @param scratch [Boolean] a `chi scratch` session (its terminal's
      #   AttachLauncher): its worker runs a scratch Engine and deletes it
      #   once its last client is gone
      # @param without_cli_model [Boolean] a session apart from the run this
      #   process belongs to (forward's): config's default model, and a
      #   `chi --model X` of that run in neither the session nor its worker's
      #   environment; not with +model_name+
      # @param client_id [String, nil] who sent +prompt+ (a ClientId); required
      #   even when nil is intentional for a session with no initial prompt
      # @param reply_for [ReplyFor, nil] what the surface +prompt+ was sent
      #   from can show: its first turn's (Session#first_turn_reply_for)
      # @param session_id [String, nil] an id reserved by a durable operation
      # @param driver [String, nil, Symbol] its driver (Session#driver):
      #   :creator (the default) is +client_id+ when it is an agent's; a
      #   continue passes the previous link's, nil included
      # @return [Session] with #seed_images_dropped: refs whose file was gone,
      #   #notice_lines: what the create says in the new conversation (a named
      #   model its host's saved list doesn't have, then the settings the
      #   model changed), and #model_warning: the lines that could not be
      #   saved there, for the caller to print
      def spawn_session(prompt:, client_id:, mode: "assist", working_directory: nil, model_name: nil, state_dir: nil,
                        parent_id: nil, messages: [], images_from: nil, preview: nil, title: nil, delegate: false,
                        setup: SessionSetup.new, continues: nil, note: nil, note_source: "chi", before_spawn: nil,
                        review: nil, verify_fresh: nil, scratch: false, session_id: nil, driver: :creator,
                        notices: nil, create_notice_result: false,
                        resolved_model_name: nil, model_typed: nil, kit_bundles: nil, bundles: [],
                        without_cli_model: false, reply_for: nil)
        sd = state_dir || Session.default_state_dir
        raise ArgumentError, "invalid session id #{session_id.inspect}" if session_id && !Session.valid_id?(session_id)
        raise IdTaken, "existing session id #{session_id.inspect}" if session_id && Session.exist?(session_id, state_dir: sd)

        # The resolved ref is stored (a resumed session keeps its model when an
        # alias is retargeted), with the name as typed beside it. Continue can
        # supply both after its one alias resolution; fresh spawns resolve here.
        requested_model = model_name.to_s.strip
        model_name = ModelProfile.default_without_cli if without_cli_model
        parsed = nil
        if model_typed
          typed = model_typed
        else
          typed, parsed = Samagotchi::ModelProfile.check_host_with_ref!(
            Samagotchi::ModelProfile.required_model_name(model_name)
          )
        end
        ref = resolved_model_name || (parsed ? parsed.ref : HostConfig.model_ref(typed).ref)
        new_model = names_new_model?(requested_model, ref, source_id: parent_id || continues, state_dir: sd)
        model_warning = Samagotchi::ModelProfile.model_warning(typed) if new_model
        setup, notices = fit_setup(setup, typed, parsed, new_model: new_model) unless notices
        session = Session.new_session(
          mode: mode,
          model_name: ref,
          model_typed: typed == ref ? nil : typed,
          working_directory: working_directory || Dir.pwd,
          parent_id: parent_id,
          messages: messages,
          delegate: delegate,
          setup: setup,
          continues: continues,
          review: review,
          scratch: scratch
        )
        session.id = session_id if session_id
        session.toolkit = Toolkit.configured(delegate: delegate) if session.toolkit.nil?
        session.toolkit_origin = setup.toolkit_origin || "default"
        if setup.bundles_out.nil?
          session.bundles_out = SessionBundles.configured(named: bundles | Array(kit_bundles&.call(session.toolkit.name)))
        end
        # Saved before the worker starts: its first turn is already the requester's.
        session.verify_fresh = verify_fresh
        session.model_warning = model_warning
        # With no prompt there is no first turn to run (an attaching UI sends
        # the prompts), so the session starts idle.
        session.status = prompt.to_s.strip.empty? ? Session::STATUS_IDLE : Session::STATUS_RUNNING
        session.last_prompt = prompt
        # The first prompt's turn gets an id like a sent message's, so a wait
        # for it can name it (chi send --new --wait, chi web's create): the
        # worker runs it with that origin, and its reply file and last_turn
        # carry the id.
        unless prompt.to_s.strip.empty?
          session.first_turn_id = SecureRandom.uuid
          # Who sent it when no person did (a delegating parent, a
          # schedule), and a person's screen (a web tab, a TUI), so its
          # first turn is interactive as their next one is
          # (ctx.turn_interactive?: a dormant peer send asks there); chi
          # send's and no sender's run as the owner's (ClientId::FIRST_PROMPT).
          session.first_turn_client_id = client_id if !ClientId.human?(client_id) || ClientId.interactive?(client_id)
          session.first_turn_reply_for = reply_for&.to_file
        end
        # With a prompt or without (chi send --new's idle create, its line
        # sent next): its creator's first turn is the driver's too.
        session.driver = driver == :creator ? (client_id if ClientId.agent?(client_id)) : driver
        # The messages come with the first turn: until then this is the only
        # preview a list has.
        session.first_preview = Session.preview_of(preview.to_s.strip.empty? ? prompt : preview)
        session.title = title
        session_dir = Session.session_dir(session.id, state_dir: sd)
        # Starting before its file exists: the file is never there unowned and
        # unmarked (a sweep would take a scratch session from under its
        # worker). spawn_worker_for_session hands it to the starter.
        StartingMarker.mark(session.id, state_dir: sd)
        saved = false
        save_notices = lambda do
          next if saved

          saved = true
          write_spawn_notices(session, notices, state_dir: sd)
        end
        begin
          unless session.messages.empty?
            session.messages, dropped = ImageStore.copy_refs(session.messages, from: images_from, to: session_dir)
            session.seed_images_dropped = dropped
          end
          setup_session_directory(session_dir, session, state_dir: sd)
          notes = note.is_a?(String) ? [{ text: note }] : Array(note)
          notes.each { |fields| SessionInbox.write_note(session.id, **fields, source: note_source, state_dir: sd) }
          before_spawn&.call(session, &save_notices)
          save_notices.call
          if create_notice_result
            Degrade.call(:worker, "create_notice_result_write_failed", sid: session.id) do
              CreateNoticeResult.write(session, state_dir: sd)
            end
          end
          spawn_worker_for_session(session, state_dir: sd, without_cli_model: without_cli_model)
        rescue StandardError
          # Nothing is starting: a caller's cleanup (a continue's failed link) may delete it.
          StartingMarker.clear(session.id, state_dir: sd)
          raise
        end
        session
      end

      # Whether the caller chose a model for this session: one it named that
      # isn't what the session it comes from (a parent, a continue's previous
      # link) runs on already. Only then is there something to say about it:
      # the default, a same-model fork or child and an unchanged link make no
      # line and no request.
      private def names_new_model?(named, ref, source_id:, state_dir:)
        return false if named.empty?
        return true unless source_id

        Session.load(source_id, state_dir: state_dir, messages: false).model_name != ref
      rescue Session::NotFound, Session::Corrupted, KeyError # no source to compare with: the named model counts as new
        true
      end

      # +setup+ with its own thinking and context budget fitted to the model
      # the caller chose, and the lines saying so. A create keeps the level
      # given with an alias that has its own (alias_level: nil): clearing it
      # is /model's and a continue's.
      # @return [Array(SessionSetup, SpawnNotices)]
      private def fit_setup(setup, typed, parsed, new_model:)
        own_values = !setup.thinking.nil? || (setup.llm_context && !setup.llm_context.empty?)
        return [setup, SpawnNotices.new] unless new_model && own_values

        require_relative "../model_switch_effects"
        effects = ModelSwitchEffects.for_session(setup, typed, explicit: true, resolved_ref: parsed, alias_level: nil)
        [ModelSwitchEffects.apply_to_setup(setup, effects), SpawnNotices.new(lines: effects.lines)]
      end

      # Canonical candidate order is the retarget notice, then effect lines.
      # An independent clearing line is added only when no effect describes
      # the same clearing; an effect line wins because it can carry the
      # override explanation. Exact duplicates are removed without reordering.
      def canonical_notice_lines(retarget: nil, effects: nil, clearing: nil)
        effect_lines = effects.respond_to?(:lines) ? effects.lines : Array(effects)
        lines = [retarget, *effect_lines].compact.map(&:to_s).reject(&:empty?).uniq
        if clearing
          clearing_base = clearing.to_s.split("; ", 2).first
          matching_effect = effect_lines.any? { |line| line.to_s.split("; ", 2).first == clearing_base }
          lines << clearing.to_s if !matching_effect && !lines.include?(clearing.to_s)
        end
        lines
      end

      # Write one spawn-time notice batch (the given warnings, the session's
      # own #model_warning, the lines) and put its confirmed/fallback split on
      # the transient session readers: #model_warning is then only what could
      # not be saved. A failed batch is logged once; the worker still starts.
      private def write_spawn_notices(session, notices, state_dir:)
        degrade_event = "model_switch_effects_notice_failed"
        warnings = [*notices.warnings, session.model_warning].compact.uniq
        infos = canonical_notice_lines(effects: notices.lines) - warnings
        lines = warnings + infos
        if lines.empty?
          result = SpawnNoticeResult.empty
          session.notice_lines = result.saved_lines
          session.notice_fallback_lines = result.fallback_lines
          return result
        end

        require_relative "../bridge/card_store"
        path = File.join(Session.session_dir(session.id, state_dir: state_dir), Bridge::CardStore::FILE)
        store = nil
        batch = nil
        begin
          store = Bridge::CardStore.new(path: path)
          batch = Degrade.call(:worker, degrade_event, sid: session.id) { store.save_notice_batch(infos, warnings: warnings) }
        rescue StandardError => e
          Degrade.note(:worker, degrade_event, e, sid: session.id)
        end
        unless batch
          persisted = Bridge::CardStore.persisted_notice_lines(path)
          saved = lines.select { |text| persisted.include?(text) }
          batch = Bridge::CardStore::NoticeBatchResult.new(
            saved_lines: saved, fallback_lines: lines.reject { |text| saved.include?(text) }
          )
        end
        warning = batch.fallback_lines.join("; ")
        result = SpawnNoticeResult.new(saved_lines: batch.saved_lines, fallback_lines: batch.fallback_lines,
                                       model_warning: warning.empty? ? nil : warning)
        session.notice_lines = result.saved_lines
        session.notice_fallback_lines = result.fallback_lines
        session.model_warning = result.model_warning
        result
      end

      # Ensure an existing session has a live worker process.
      # Returns the loaded session after state reconciliation.
      # @raise [OwnedByTUI] when the interactive TUI owns the session
      # @yieldparam outcome [Symbol] what it did, when a block is given:
      #   :woken (it spawned the worker), :live (a worker holds the session,
      #   or took it since the first read) or :starting (another start is
      #   pending, or won the claim)
      def resume_session(session_id, state_dir: nil)
        session, outcome = resume(session_id, state_dir: state_dir)
        yield outcome if block_given?
        session
      end

      # resume_session's work, with its outcome.
      # @return [Array(Session, Symbol)]
      private def resume(session_id, state_dir:)
        sd = state_dir || Session.default_state_dir
        session = Session.load(session_id, state_dir: sd)
        # Its terminal's worker came from spawn_session; nothing wakes another.
        raise ScratchSession, session.id if session.scratch

        presence = WorkerPresence.read(session.id, state_dir: sd, owner: session_owner(session.id, state_dir: sd))
        raise OwnedByTUI, session.id if presence.tui_owned?
        # A storage migration's hold is no worker: the one spawned waits for
        # it (WorkerBoot#owner_lock_for).
        return [session, :live] if presence.owned? && !presence.migrating?

        # A worker being started for it, by this process or another (chi web,
        # a `chi send`, a child's ring; a continue moving delegates to its new
        # link), may not hold the lock yet: a second one would only lose it,
        # or race the move (#resume_held_off?).
        return [session, :starting] if presence.resume_held_off?

        claimed = claim_start(session.id, state_dir: sd, stopped: presence.stop_marked?)
        return [session, claimed] unless claimed == :claimed

        # The new worker must not find the session stopped (it would exit).
        # Nothing else is written: the file is the worker's, which turns a
        # status from before it idle under the lock (Worker#settle_stale_status).
        begin
          Session.clear_stopped(session.id, state_dir: sd)
          spawn_worker_for_session(session, state_dir: sd)
        rescue StandardError
          # Its claim holds nothing now (a command or the options failed
          # before Process.spawn): no 60 s hold-off.
          StartingMarker.clear(session.id, state_dir: sd)
          raise
        end
        [session, :woken]
      end

      # A ring waits in a parent's children/ (a failed continue's previous
      # link got rings back): wake it as the ring's own delivery would
      # (InboxDelivery.wake :ring, its WakePolicy). Not for a parent that is
      # gone, stopped (the stop marker; the file's status never decides),
      # archived, a scratch session, a one-turn run's or owned, or a
      # continue's new link still taking its delegates (its own spawn
      # comes): the ring waits on disk for whoever runs it next. The check
      # and the resume run under the session's transition lock, held shared
      # (InboxDelivery.wake's hold: the resolved link's), so a stop (which
      # takes it exclusively for its mark and TERM) lands before the check
      # or after the start, never between them; a transition holding it now
      # leaves the ring on disk (:busy, or :continued naming no one here:
      # the continue carries the rings). Inside a continue's own hold (its
      # undo: wake_for_rings) the hold passes through. An archived parent
      # with a later link wakes that link (one hop: ChildReports reads its
      # predecessor's rings, no further).
      # @return [Symbol] :woken, or why not (:gone, :deleting: a deleter
      #   holds its lock, :stopped, :archived, :scratch, :owned, :starting,
      #   :busy / :continued: a transition holds it)
      def wake_for_report(session_id, state_dir: nil)
        sd = state_dir || Session.default_state_dir
        outcome = InboxDelivery.wake(:ring, session_id, state_dir: sd, owner: ->(id) { session_owner(id, state_dir: sd) },
                                                       hold: :shared).wake
        outcome == :live ? :owned : outcome
      end

      # Start a worker for a delivery whose WakePolicy decided :start
      # (InboxDelivery.deliver): resume_session, which keeps its own checks
      # (a claim on the starting marker: of starts racing, one spawns),
      # logged as +event+.
      # @param event [Symbol] :delegate_woke_parent (a ring), :context_woke_session (a push) or
      #   :peer_woke_session (a peer's say), :schedule_woke_session (a tick: a
      #   message waits in its session)
      # @return [Symbol] :woken (this start spawned it), :starting (another
      #   start won the claim, or is pending), :live (a worker took it since)
      #   or :owned (a one-turn chi run or its terminal's scratch session did)
      def start_for_inbox(session_id, state_dir:, event:)
        # A stand-in resume_session that yields nothing counts as a start.
        outcome = :woken
        resume_session(session_id, state_dir: state_dir) { |done| outcome = done }
        return outcome unless outcome == :woken

        details = event == :delegate_woke_parent ? { parent: session_id[0, 8] } : { sid: session_id[0, 8] }
        Log.info(:worker, event, **details)
        :woken
      rescue OwnedByTUI
        :owned
      end

      # Take the start for resume_session: the marker claimed (of resumes
      # racing from any processes, one claims it), then the owner read
      # again: a worker that took the lock since the first read cleared an
      # earlier start's marker, and keeps the session. After a stop, a start
      # marked before it is taken over (a stop cancels the hold-off), one a
      # resume made after it holds (two sends after a stop start one worker).
      # A storage migration holding the lock is no worker: the claim spawns.
      # @return [Symbol] :claimed (this resume spawns), :starting (another
      #   start holds the claim) or :live (a worker took the lock since)
      private def claim_start(session_id, state_dir:, stopped:)
        over_before = stopped ? stopped_at(session_id, state_dir) : nil
        return :starting unless StartingMarker.claim(session_id, state_dir: state_dir, over_before: over_before)
        return :claimed unless session_owner(session_id, state_dir: state_dir)&.then { |owner| !owner.migrating? }

        StartingMarker.clear(session_id, state_dir: state_dir)
        :live
      end

      # When the stop marker was written (Session.stopped_at); nil when it
      # is gone (another resume cleared it: its start came after the stop,
      # and holds).
      private def stopped_at(session_id, state_dir) = Session.stopped_at(session_id, state_dir: state_dir)

      private def note_starter(waiter)
        @starters_mutex.synchronize do
          @starters.select! { |w| w.respond_to?(:alive?) && w.alive? }
          @starters << waiter
        end
      end

      # Forget the starters this process spawned (specs).
      def forget_spawns
        @starters_mutex.synchronize { @starters.clear }
      end

      # Starter processes are children of chi web, unlike the detached workers
      # they launch; the web restart adopts these pids before replacing itself.
      def live_spawn_pids
        @starters_mutex.synchronize do
          @starters.select! { |waiter| waiter.respond_to?(:alive?) && waiter.alive? }
          @starters.filter_map { |waiter| waiter.pid if waiter.respond_to?(:pid) }.uniq.sort
        end
      end

      private def setup_session_directory(session_dir, session, state_dir:)
        FileUtils.mkdir_p(session_dir)
        FileUtils.mkdir_p(File.join(session_dir, SessionInbox::INPUT_DIR))
        FileUtils.mkdir_p(File.join(session_dir, SessionInbox::OUTPUT_DIR))
        session.save(state_dir: state_dir)
      end

      private def spawn_worker_for_session(session, state_dir:, without_cli_model: false)
        session_dir = Session.session_dir(session.id, state_dir: state_dir)
        FileUtils.mkdir_p(session_dir)
        FileUtils.mkdir_p(File.join(session_dir, SessionInbox::INPUT_DIR))
        FileUtils.mkdir_p(File.join(session_dir, SessionInbox::OUTPUT_DIR))

        opts = spawn_options(session)
        env = opts.delete(:env)
        env = env.to_h.merge(ModelProfile.cli_model_unset(ENV.to_h.merge(env.to_h))) if without_cli_model
        command = worker_command(session.id, state_dir: state_dir)
        # Starting from here (WorkerPresence#starting?), for as long as this
        # process runs, until the spawn below names its starter.
        StartingMarker.mark(session.id, state_dir: state_dir)
        begin
          pid = env ? Process.spawn(env, *command, **opts) : Process.spawn(*command, **opts)
        rescue StandardError
          StartingMarker.clear(session.id, state_dir: state_dir)
          raise
        end
        # +pid+ is the worker's starter, which exits once the worker it forked
        # holds the lock (WorkerBoot.detach_from_spawner): the lock's pid is
        # the worker's, and the marker holds exactly while the starter runs
        # (most spawners exit right after this). The worker removes it once it
        # holds the lock (Worker#start).
        if starter_running?(pid)
          StartingMarker.mark(session.id, state_dir: state_dir, pid: pid)
          # Reaped when it exits: a long-lived spawner (chi web) keeps no zombies.
          note_starter(Process.detach(pid))
        else
          # It failed to exec or boot: nothing is starting.
          StartingMarker.clear(session.id, state_dir: state_dir)
        end
        Log.info(:worker, "spawn", sid: session.id, child_pid: pid)
        pid
      end

      # Whether the starter just spawned still runs (reaped here if it
      # already exited). Not a child of this process: nothing to wait for.
      private def starter_running?(pid)
        Process.waitpid(pid, Process::WNOHANG).nil?
      rescue Errno::ECHILD
        false
      end
    end

    extend SpawnPart
  end
end
