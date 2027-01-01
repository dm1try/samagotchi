# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "time"

require_relative "child_reports"
require_relative "client_id"
require_relative "command_intake"
require_relative "config"
require_relative "context_note"
require_relative "log"
require_relative "note_move"
require_relative "objectives"
require_relative "session"
require_relative "session_inbox"
require_relative "steer"
require_relative "turn_checkpoint"
require_relative "turn_origin"
require_relative "participants"
require_relative "plugin/reload_words"
require_relative "tools/task_record"
require_relative "worker_wakes"
require_relative "worker_inbound/mail"

module Samagotchi
  # What comes into a worker's session between turns, each kind with its
  # own save rule (the Worker runs the turns they start):
  #
  # - context notes (#absorb_notes): into the conversation, saved, then
  #   their files deleted;
  # - attached context (#absorb_context): once the conversation started,
  #   saved, then the subscriptions written; a source asking to wake may
  #   start a context wake turn (a ContextWake);
  # - a peer's mail (#absorb_mail, MailPart): one note per message, saved,
  #   then the receipts written; a message asking to wake may start a mail
  #   wake turn (a MailWake);
  # - the first prompt (#take_initial_prompt): taken once, in the file until
  #   its turn's first save; as a command (#initial_command?) the session is
  #   saved idle without it, a refused one too (#forget_initial_prompt);
  # - an input file (#take_input): a Prompt for a turn, whose own save is
  #   the turn's, or a command queued.
  class WorkerInbound
    include MailPart

    # One context wake per source in this long (D5): later changes inside
    # it arrive as notes.
    CONTEXT_WAKE_WINDOW = 600

    # A prompt to run a turn for: an input file's, or the first prompt.
    # +no_interrupt+: an offer its turn makes keeps it for its continue
    # turn; +images+: its image refs ({file:, name:}); +delivery+: the wire
    # value the sender asked for ("queue", or nil for the default
    # next_step); +origin+: a TurnOrigin (a Hash is read as one); +anchors+:
    # a Verify turn's claim, a Revise turn's draft (TurnAnchors).
    Prompt = Data.define(:text, :origin, :no_interrupt, :images, :delivery, :anchors) do
      def initialize(text:, origin: nil, no_interrupt: false, images: [], delivery: nil, anchors: nil)
        super(text:, origin: TurnOrigin.of(origin), no_interrupt:, images:, delivery:, anchors: TurnAnchors.from(anchors))
      end
    end

    # A context wake turn to run: the ContextAbsorber::Delivery that woke
    # it, whose wake note is already in the conversation as the start of
    # the turn +turn_id+.
    ContextWake = Data.define(:delivery, :turn_id) do
      def name = delivery.name
      def origin = TurnOrigin.new(client_id: "#{ClientId::CONTEXT_PREFIX}#{name}")
      # The plain note #unmark_wake puts back.
      def note = delivery.note
    end

    # A task finish wake turn to run (TaskWatch, TaskFinishNote): its wake
    # note is in the conversation as the start of the turn +turn_id+;
    # +plain_note+ is the same note without the turn start or the ask, which
    # #unmark_wake puts back after a failed or restored wake turn. +id+: the
    # finished task it runs for (the others finished with it are plain notes).
    TaskWake = Data.define(:id, :turn_id, :plain_note) do
      def name = "task #{Tools::TaskRecord.short_id(id)}"
      def origin = TurnOrigin.new(client_id: "#{ClientId::TASK_PREFIX}#{id}")
      def note = plain_note
    end

    # A save between turns (the turn's own, a command's, the notes', the
    # first prompt's): what it saves is in memory, so one that fails (disk
    # full, permissions; the next save writes it) is logged and must not
    # take the worker down with it.
    # @param at [Symbol] which save, for the log
    # @return [Boolean] whether it saved
    def self.save_or_log(at)
      yield
      true
    rescue SystemCallError, IOError => e
      Log.exception(:worker, "save_failed", e, at: at)
      false
    end

    # @param event_log [SessionObserver] the Engine's event log (the context notice)
    # @param turn_state [TurnState] the Engine's turn state (Engine#turn_state):
    #   the enqueued-id ledger a taken input claims and finishes on
    # @param wakes [WorkerWakes] the wake budget a context wake asks
    # @param awaiting_continue [#call] whether a continue offer waits
    # @param stopped [#call] whether the session was stopped on disk
    # @param queue_command [#call] (line, client_id, after_file, enqueued_id)
    #   queues a session command for the loop's next pass; after_file is the
    #   input file it came in, or nil
    # @param peer_registry [PeerRegistry, nil] the peers the loaded bundles
    #   declared (nil: no mail is taken)
    # @param peer_receipts [PeerReceipts, nil] the worker's receipts
    # @param mail_cap [#call, nil] the most characters of a peer's text a
    #   wake turn's note holds (the tool output cap)
    # @param cache_ttl [#call, nil] the host's prompt-cache TTL in seconds,
    #   nil when its requests carry no breakpoints (Engine#remote_cache_ttl:
    #   the cold hold)
    # @param wall_clock [#call] the time now (the cold hold's; read once
    #   here as this worker's start, which a note from plugins is older than
    #   when an earlier worker wrote it: #from_this_worker)
    def initialize(session:, state_dir:, session_dir:, engine:, event_log:, turn_state:, context_absorber:, wakes:,
                   awaiting_continue:, stopped:, queue_command:, peer_registry: nil, peer_receipts: nil, mail_cap: nil,
                   cache_ttl: nil, wall_clock: -> { Time.now })
      @session = session
      @state_dir = state_dir
      @session_dir = session_dir
      @engine = engine
      @event_log = event_log
      @turn_state = turn_state
      @context_absorber = context_absorber
      @wakes = wakes
      @awaiting_continue = awaiting_continue
      @stopped = stopped
      @queue_command = queue_command
      @peer_registry = peer_registry
      @peer_receipts = peer_receipts
      @mail_cap = mail_cap
      @cache_ttl = cache_ttl
      @wall_clock = wall_clock
      # A note file's name starts with its writer's time to the nanosecond
      # (SessionInbox.write_note), in this form.
      @started_stamp = wall_clock.call.strftime("%Y%m%d%H%M%S%9N")
      @initial_prompt_taken = false
      @initial_prompt_over = false
      @work_began = false
      @context_wake_waiting = false
      # The link this one continues, when its notes may still come here
      # (NoteMove.adoption): one listing, at the start.
      @note_adoption = NoteMove.adoption(session, state_dir: state_dir)
    end

    # A new session created idle with a private command line as its preview
    # (chi send --new -m "/x …", a web create: the line is sent next, and
    # the Bridge refuses it): its words leave the preview before any client
    # can reach this worker, so no list shows them. Once, at the start.
    # A first prompt still to run (.initial_prompt_pending?) is left alone:
    # #initial_command? refuses a private one, and blanks it, on the first
    # pass, and an owner's /callback first prompt still runs.
    def forget_private_preview
      return if self.class.initial_prompt_pending?(@session)
      return unless @session.messages.empty? && private_line?(@session.first_preview)

      @session.first_preview = ""
      @session.last_prompt = "" if private_line?(@session.last_prompt)
      save(:private_preview)
    end

    # Take the notes written to the link this session continues since it
    # was continued (NoteMove::Adoption): a writer that resolved the old id
    # just before this link was saved, an older chi's. Each pass, before
    # the notes are read; a failure is logged, the pass goes on.
    # @return [Array<String>] the note files adopted
    def adopt_notes
      @note_adoption ? @note_adoption.call : []
    rescue StandardError => e
      Log.warn(:worker, "notes_adopt_failed", sid: @session.id[0, 8], error: e.class.name, msg: e.message)
      []
    end

    # Add the queued context notes to the conversation (between turns only,
    # on the loop's thread), save, then delete their files: a crash before
    # the delete leaves them claimed, and Engine#add_context_note skips a
    # note the saved conversation already holds. A failed save keeps the
    # files too: the next pass claims them again, finds them in the
    # conversation and saves again. Not activity: a note alone neither
    # starts a turn nor keeps an idle worker up. Of the objectives notes in
    # a batch only the newest goes in: each is a whole list, so the older
    # ones (edits made during a turn) would only be sent for nothing.
    # A note from plugins an earlier worker wrote is dropped
    # (#from_this_worker), and of a bundle's switch notes only the newest
    # goes in (#newest_switches). The predecessor's late notes come first
    # (#adopt_notes).
    def absorb_notes
      adopt_notes
      files = SessionInbox.find_new_note_files(@session_dir)
      return if files.empty? || @stopped.call

      # Under the objectives' lock: an edit reads the conversation and then the
      # pending file, so it must see this whole step or none of it.
      Objectives.with_lock(@session_dir) do
        claimed = files.filter_map { |file| SessionInbox.claim_note_file(file) }
        notes = newest_switches(from_this_worker(claimed.filter_map { |file| SessionInbox.read_note(file) }))
        newest_list = notes.reverse.find { |note| note[:objectives] }
        notes.each do |note|
          @engine.add_context_note(@session, note) if !note[:objectives] || note.equal?(newest_list)
        end
        next unless save(:notes)

        claimed.each { |file| FileUtils.rm_f(file) }
      end
    end

    # The notes but those from plugins (Plugin::ReloadWords::NOTE_SOURCE)
    # written before this worker started: a trial ends with its worker, so
    # an earlier worker's switch or hook failure is false for this one (a
    # note a continue moved here, one adopted, one left when a worker left).
    # Their files go with the batch's; one log record.
    def from_this_worker(notes)
      old, kept = notes.partition do |note|
        note[:source] == Plugin::ReloadWords::NOTE_SOURCE && note[:note_id].to_s < @started_stamp
      end
      Log.info(:worker, "plugin_notes_dropped", sid: @session.id.to_s[0, 8], count: old.size) unless old.empty?
      kept
    end
    private :from_this_worker

    # Of a batch's switch notes from plugins, only the newest per bundle
    # (several /reload NAME with no pass between, as a running turn's end
    # runs them): it says what runs now. One already in the conversation
    # stays (history only grows at its end).
    def newest_switches(notes)
      newest = {}
      notes.each { |note| (bundle = switch_bundle(note)) && newest[bundle] = note }
      kept = notes.reject { |note| (bundle = switch_bundle(note)) && !newest[bundle].equal?(note) }
      Log.info(:worker, "plugin_switch_notes_merged", sid: @session.id.to_s[0, 8], count: notes.size - kept.size) if kept.size < notes.size
      kept
    end
    private :newest_switches

    def switch_bundle(note)
      Plugin::ReloadWords.switch_note_bundle(note[:text]) if note[:source] == Plugin::ReloadWords::NOTE_SOURCE
    end
    private :switch_bundle

    # The attached context's notes (ContextAbsorber), between turns. Not
    # into a session with no turn yet (+before_turn+: one is about to
    # run): auto-attached context alone doesn't make a session worth
    # keeping. Saved, then the subscriptions written (a crash between the
    # two re-delivers; the note ids dedupe).
    # +wake+: the session is idle with nothing queued, so a delivery with a
    # wake note (an update whose source asked to wake, or a session push
    # source's first text that asked) may start a turn (#context_wake_for):
    # its wake note goes in as the turn's first message.
    # +owner_turn+: that turn is the owner's own message, so a held
    # source's note (chi page expect) comes too.
    # @return [ContextWake, nil] the wake turn to run now
    # @raise [SystemCallError, IOError] the caller logs it (context_failed)
    def absorb_context(before_turn: false, owner_turn: false, wake: false)
      @context_wake_waiting = false
      return nil unless before_turn || conversation_started?
      return nil if @stopped.call

      batch = @context_absorber.pending(owner_turn: owner_turn)
      return nil unless batch

      if wake && context_wake_waiting_for?(batch)
        @context_wake_waiting = true
        return nil
      end

      waking = wake ? context_wake_for(batch) : nil
      turn_id = SecureRandom.uuid if waking
      batch.deliveries.each do |delivery|
        next unless delivery.note

        note = delivery == waking ? delivery.wake_note.merge(turn_start: true, turn_id: turn_id) : delivery.note
        @engine.add_context_note(@session, note)
      end
      # Saved even when every note was there already: after a failed save
      # they are in memory only.
      return nil if batch.notes.any? && !save(:context)

      @context_absorber.commit(waking ? woken(batch, waking) : batch)
      waking && ContextWake.new(delivery: waking, turn_id: turn_id)
    end

    # Whether #absorb_context left an eligible wake batch uncommitted for
    # the start grace, so the idle loop can revisit it when grace expires.
    def context_wake_waiting? = @context_wake_waiting

    # A failed wake turn kept nothing but its note: the note goes back to
    # a plain note (no turn start, the background wording), so a reload
    # draws no empty turn for it. +wake+: a ContextWake, a TaskWake or a
    # MailWake.
    # @return [Boolean] whether it put one back
    def unmark_wake(wake)
      messages = @engine.messages_checkpoint
      index = messages.index { |m| m[:turn_start] && m[:turn_id] == wake.turn_id }
      return false unless index

      messages[index] = ContextNote.message(**wake.note)
      @engine.rollback_to(messages)
      true
    end

    # SessionInbox.initial_prompt_pending?.
    def self.initial_prompt_pending?(session) = SessionInbox.initial_prompt_pending?(session)

    # The first prompt (.initial_prompt_pending?), taken once by this worker.
    # It stays in the file: its turn's first save puts it in the conversation,
    # which ends the pending, and a worker killed before that save leaves it
    # to the next one.
    # @return [String, nil]
    def take_initial_prompt
      return nil if @initial_prompt_taken

      @initial_prompt_taken = true
      return @session.last_prompt if self.class.initial_prompt_pending?(@session)

      initial_prompt_over!
      nil
    end

    # The first prompt's run is over and nothing of it is in the conversation
    # (it was refused): no later worker runs it.
    def forget_initial_prompt
      initial_prompt_over!
      return unless self.class.initial_prompt_pending?(@session)

      @session.last_prompt = ""
      save(:initial_prompt)
    end

    # The first prompt's origin: the turn id spawn_session gave it (a wait
    # for it, --new --wait, names it) and who sent it when no person did
    # (Session#first_turn_client_id: a delegating parent, a schedule). A
    # delegate child's task is its parent's even without the field (one
    # spawned by an older chi, or by a caller that names no sender). Else
    # the owner's (ClientId::FIRST_PROMPT): chi send's and no sender's save
    # none (a web tab's or a TUI's does, from this chi on), nor did one from
    # before either field.
    # @return [TurnOrigin]
    def initial_origin = self.class.initial_origin(@session)

    def self.initial_origin(session)
      client_id = session.first_turn_client_id
      client_id ||= ClientId.delegate(session.parent_id) if session.delegate? && session.parent_id
      TurnOrigin.of(client_id: client_id || ClientId::FIRST_PROMPT, enqueued_id: session.first_turn_id)
    end

    # What the first prompt points at: a Verify fresh child's claim, and the
    # surface its reply is for (Session#first_turn_reply_for).
    # @return [TurnAnchors]
    def initial_anchors = self.class.initial_anchors(@session)

    def self.initial_anchors(session)
      TurnAnchors.new(verify: session.verify_fresh&.anchor, reply_for: session.first_turn_reply_for)
    end

    # Its worker crashed before the first prompt's turn began
    # (#initial_prompt_over?): the prompt waits in input/, as a message sent
    # since does, and the next start runs it, once: its file is written as one
    # already tried (#take_input drops it at the next crash), and a refused
    # prompt's is dropped (SessionInbox.input_taken?). last_prompt then says
    # why the worker crashed (Session.mark_error; a session already errored
    # holds only that). Named by the session's creation, so it runs before what
    # was sent since. Not a schedule's: its next firing sends it again, and skips a session with a
    # prompt queued.
    # @param session [Session]
    def self.requeue_initial_prompt(session, session_dir)
      return if session.status == Session::STATUS_ERROR || !initial_prompt_pending?(session)

      origin = initial_origin(session)
      return if ClientId.schedule?(origin.client_id)

      kept = SessionInbox.write_input(session_dir, prompt: session.last_prompt, client_id: origin.client_id,
                                                   enqueued_id: origin.enqueued_id, delivery: Delivery::QUEUE,
                                                   anchors: initial_anchors(session), retried: true,
                                                   now: Time.parse(session.created_at).localtime)
      Log.info(:worker, "first_prompt_requeued", kept: !!kept, enqueued_id: origin.enqueued_id)
    rescue ArgumentError => e
      # A created_at that is no time: the crash is still marked.
      Log.warn(:worker, "first_prompt_requeue_failed", error: e.class.name, msg: e.message)
    end

    # A turn begins (Worker#run_engine_turn): from here on its own record says
    # how it ended, and a crash doesn't bring its message back.
    # @param first [Boolean] it is the first prompt's
    def turn_began!(first: false)
      @work_began = true
      initial_prompt_over! if first
    end

    # The first prompt must not run again: its turn began (#turn_began!), it
    # was refused or was a command, or this worker found none.
    def initial_prompt_over! = @initial_prompt_over = true

    def initial_prompt_over? = @initial_prompt_over

    # The first prompt as a command (queued): the session was saved as
    # running for a turn that won't run.
    # @return [Boolean] whether it was one
    def initial_command?(prompt)
      return false unless queue_as_command(prompt, initial_origin)

      initial_prompt_over!
      # A private first prompt (refused): its words leave the session's
      # preview too, so no list shows them (spawn_session saved them there).
      @session.first_preview = "" if private_line?(prompt)
      @session.last_prompt = ""
      @session.status = Session::STATUS_IDLE
      save(:initial_command, unless_stopped: true)
      true
    end

    # Claim +input_file+ and yield its Prompt (the turn runs in the block),
    # deleting the claimed file after. Nothing is yielded for a file
    # another reader claimed, an empty line or a command (queued). Past a
    # signal's grace (SignalGracePart) the worker ends in here: the file stays,
    # and the next worker tells whether the message ran (LeftInputs). An
    # error is the worker's crash: a message whose work hadn't begun goes back
    # to wait for the next start, once (#keep_crashed).
    def take_input(input_file)
      claimed_file = SessionInbox.claim_input_file(input_file)
      return unless claimed_file

      @work_began = false
      begin
        input = SessionInbox.read_input(claimed_file)
        enqueued_id = input.origin.enqueued_id
        if removed?(enqueued_id) || SessionInbox.input_taken?(@session_dir, @session, enqueued_id) || !@turn_state.claim_enqueued_id(enqueued_id)
          Log.info(:worker, "duplicate_input_dropped", enqueued_id: enqueued_id)
          return
        end
        begin
          return if input.prompt.to_s.strip.empty?

          # A private line (a private command, /callback's) goes to
          # #queue_as_command with images too: it refuses it, never a turn.
          private_line = private_line?(input.prompt)
          if (input.images.empty? || private_line) &&
             queue_as_command(input.prompt, input.origin, File.basename(input_file), images: !input.images.empty?)
            return
          end

          drop_command_preview(input.origin)
          yield Prompt.new(text: input.prompt, origin: input.origin, no_interrupt: input.no_interrupt, images: input.images,
                           delivery: input.delivery, anchors: input.anchors)
        ensure
          @turn_state.finish_enqueued_id(enqueued_id)
        end
      rescue SignalException
        claimed_file = nil
        raise
      rescue StandardError, ScriptError, SystemStackError, NoMemoryError
        # Not deleted while it is moved: a signal may end the worker there.
        file = claimed_file
        claimed_file = nil
        claimed_file = file unless keep_crashed(file, input&.origin)
        raise
      ensure
        FileUtils.rm_f(claimed_file) if claimed_file
      end
    end

    # Whether the session has had a turn: a user or assistant message.
    def conversation_started?
      Array(@session.messages).any? { |m| %w[user assistant model].include?(m[:role].to_s) }
    end

    private

    # A session whose first line was a command (/cap 5 on the start page) is
    # named by it, until the owner's first message, about to run, names it:
    # the turn's save derives the preview from that (as after /title,
    # TitleCommand). Not a plugin's prompt, which its command wrote
    # (/coordinate GOAL names the session better); a title stays. And only a
    # session's own first line: a continue's link and a fork have the name of
    # the one before them, and once a turn began (+last_prompt+: a failed one
    # leaves no message) the name is that turn's.
    def drop_command_preview(origin)
      return if @session.continues || @session.parent_id || !@session.last_prompt.to_s.empty?
      return unless ClientId.owner?(origin.client_id) && @engine.command_registry.command?(@session.first_preview.to_s)
      return if Array(@session.messages).any? { |m| m[:role].to_s == "user" }

      @session.first_preview = ""
    end

    # Whether its sender took the message +id+ back (×): of two files with one
    # id (a retry's) that removes one. With the event log held, as the removal
    # is: one that loses its file to a turn's claim takes its tombstone back.
    def removed?(id) = @event_log.synchronize { SessionInbox.removed?(@session_dir, id) }

    # The message this worker crashes on, back in input/ for the next start
    # (SessionInbox.put_back). Not one whose work began (#turn_began!, a
    # command), one put back before (it would crash each worker), or a
    # schedule's (its next firing sends it again, and skips a session with a
    # prompt queued): it is dropped, and a settled record ends its wait. One
    # that can't be moved stays claimed (LeftInputs).
    # @param origin [TurnOrigin, nil] nil: the file couldn't be read
    # @return [Boolean] whether its file stays
    def keep_crashed(claimed_file, origin)
      return false if @work_began

      kept = !ClientId.schedule?(origin&.client_id) && SessionInbox.put_back(claimed_file)
      unless kept
        TurnCheckpoint.record_refused(@session_dir, origin&.enqueued_id, reason: TurnCheckpoint::WORKER_CRASHED,
                                                                         author: origin&.participant_author)
      end
      Log.info(:worker, "crashed_input", fate: kept ? :kept : :dropped, enqueued_id: origin&.enqueued_id)
      kept
    rescue StandardError => e
      Log.warn(:worker, "crashed_input_failed", error: e.class.name, msg: e.message)
      true
    end

    # Whether +text+ is a line whose words stay out of sight: a private
    # command's or /callback's.
    def private_line?(text)
      registry = @engine.command_registry
      registry.private_command?(text.to_s) || registry.private_args?(text.to_s)
    end

    # +unless_stopped+: skipped when the session was stopped meanwhile (chi
    # sessions stop, from another process: its marker file,
    # Session.mark_stopped, which a load reads over the saved status). The
    # save couldn't hide the stop; it is left out so the file stays as the
    # stop found it, the worker's idle status unwritten.
    def save(at, unless_stopped: false)
      self.class.save_or_log(at) do
        @session.save(state_dir: @state_dir) unless unless_stopped && @stopped.call
      end
    end

    # A session command sent as a message (chi send -m "/model x", a web
    # page's first message) runs as the command, as the Bridge does for a
    # POST /turn; an unknown /word stays a prompt. Queued: the loop's next
    # pass runs it. A participant's is refused (dropped, with its audit
    # line): commands and shell lines are the owner's (chi web and the
    # Bridge refuse them first; this is the worker's own layer). From a
    # sender that may not send commands (CommandIntake.allowed?: a
    # delegate, a schedule, a plugin...) a /word line is a prompt, and a
    # shell line is queued for Worker#run_command_line to refuse, so its
    # sender and the UIs see the refusal as the command's error.
    # A private command (Commands::Registry#private_command?) is refused
    # for every sender, and a private_args line (/callback's) that can't run
    # as a command (+images+, or a sender that may not send commands) is
    # refused as the Bridge refuses it: never a model turn
    # (Bridge#queue_command announces the refusal, the line hidden).
    # @return [Boolean] whether +text+ was one
    def queue_as_command(text, origin, after_file = nil, images: false)
      registry = @engine.command_registry
      return false unless registry.command?(text.to_s)

      if origin.participant?
        @work_began = true
        Log.warn(:worker, "participant_command_refused", participant: origin.participant_author)
        Participants.log(@session.id, :refused, state_dir: @state_dir, participant: origin.participant_id,
                                                what: "command", reason: "not_permitted")
        return true
      end
      if registry.private_command?(text.to_s) ||
         (registry.private_args?(text.to_s) && (images || !CommandIntake.allowed?(origin.client_id)))
        @work_began = true
        @queue_command.call(text, origin.client_id, after_file, origin.enqueued_id, refused: true)
        return true
      end
      # A ! line from a sender that may not run one (an agent's too:
      # CommandIntake.refused?, asked first) is queued for its refusal
      # (Worker::CommandQueue#command_result).
      return false unless CommandIntake.refused?(text, origin.client_id) || CommandIntake.allowed?(origin.client_id)

      @work_began = true
      @queue_command.call(text, origin.client_id, after_file, origin.enqueued_id)
      true
    end

    # The delivery in +batch+ that may start a wake turn now: it has a wake
    # note (ContextAbsorber decides: its source asked, wake: true),
    # context.wake is on, the wake budget is open (WorkerWakes#context_open?:
    # no continue offer, not paused, under session.max_wakes, past the start
    # grace) and the source hasn't woken the session in the last
    # CONTEXT_WAKE_WINDOW. The others stay plain notes. Within the start
    # grace a change is a note: it came while the session was away. The
    # gate reads WorkerWakes#wake_hold, and so does
    # #context_wake_waiting_for?. (A peer agent's messages have their own
    # path and budget: #absorb_mail.)
    def context_wake_for(batch, now: Time.now)
      candidates = batch.deliveries.select(&:wake_note)
      return nil if candidates.empty? || !context_wakes_on?
      return nil unless @wakes.context_open?(awaiting_continue: @awaiting_continue.call, names: candidates.map(&:name))

      candidates.find { |delivery| !woke_lately?(delivery.subscription, now) }
    end

    # Whether a wake in +batch+ would run but for the start grace: the
    # context gate open apart from it (WorkerWakes#context_ready?), and a
    # candidate the 10-minute window lets through.
    def context_wake_waiting_for?(batch)
      return false unless @wakes.in_grace?

      candidates = batch.deliveries.select(&:wake_note)
      return false if candidates.empty? || !context_wakes_on?

      awaiting = @awaiting_continue.call
      return false unless @wakes.context_ready?(awaiting_continue: awaiting, names: candidates.map(&:name))

      candidates.any? { |delivery| !woke_lately?(delivery.subscription, Time.now) }
    end

    # A peer's message waits as a note (#absorb_mail): the UIs hear it once
    # per interactive input (WorkerWakes#notice_peer_budget!). +label+: the
    # peer's name ("Codex"), +key+: the budget that holds it.
    def peer_held(label, key)
      return unless label && @wakes.notice_peer_budget!

      turns = key == ChildRing::MAX_WAKES_KEY ? @wakes.max : @wakes.peer_turns
      @event_log.announce(type: :hook_notice, hook: "context", level: :info, between_turns: true,
                          text: "#{label} answered again; it waits as a note for your next message " \
                                "(#{turns} wake turn#{"s" if turns != 1} in a row, #{key})")
    end

    def context_wakes_on? = Config.get("context.wake") != false

    def woke_lately?(subscription, now)
      at = subscription&.wakes_at && Time.iso8601(subscription.wakes_at)
      at ? now - at < CONTEXT_WAKE_WINDOW : false
    rescue ArgumentError
      false
    end

    # +batch+ with +waking+'s subscription recording the wake (the 10-minute window).
    def woken(batch, waking)
      stamped = waking.with(subscription: waking.subscription.with(wakes_at: Time.now.iso8601))
      batch.with(deliveries: batch.deliveries.map { |delivery| delivery == waking ? stamped : delivery })
    end
  end
end
