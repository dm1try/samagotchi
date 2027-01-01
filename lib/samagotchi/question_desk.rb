# frozen_string_literal: true

require "json"
require "monitor"
require "securerandom"
require "time"

require_relative "client_id"
require_relative "degrade"
require_relative "guardrails/approval"
require_relative "hook_question"
require_relative "log"
require_relative "pending_question"
require_relative "question_answer"
require_relative "tools/ask_user_question"
require_relative "guardrails/parent_policy"
require_relative "unanswered_limit"

module Samagotchi
  # An Engine's question flow: the one open question (ask_user_question, a
  # hook's ask_user, a guardrail approval), its answer and its cancel, shared
  # by every UI. The turn thread blocks in #open_question; the UIs answer or
  # cancel from theirs (a --non-interactive run dismisses it inline through
  # the sync handler).
  #
  # A standing question (#post: a worker's step-limit question, kind
  # "continue") blocks nobody: it waits between turns, its answer goes to
  # its on_answer, and its poster withdraws it (#withdraw). It can't be
  # dismissed. One question stays pending at a time: a question opened
  # while one stands supersedes it (withdrawn, reason "superseded"), and
  # once that one closes the standing one is offered again
  # (on_superseded_close); one posted while another is open waits for it
  # the same way.
  #
  # Two threads may ask at once (the turn's, for an approval; an anytime
  # command's ctx.ask_user on its own). The second one waits in line
  # (#take_floor) until the first has closed, been saved and been announced,
  # so @pending, @answer and @cancel_reason are always one question's. A
  # question in line has no id and no card yet; a Stop of its turn, its
  # watch or the worker leaving (#leave) ends it there.
  #
  # What it needs from the Engine comes through lookups, read at call time.
  class QuestionDesk
    # Raised by #answer when the question it targets is no longer open
    # (never asked, superseded, already answered or cancelled). A subclass
    # of ArgumentError for existing callers; transports map it to 409 Conflict.
    class NotPending < ArgumentError; end

    # Raised by #answer when a parent agent's answer (chi answer's client
    # id) picks an option this worker's strategy keeps parents from
    # (Guardrails::ParentPolicy). The question stays open; transports map
    # it to 403.
    class Refused < StandardError
      # @return [Symbol] ParentPolicy.refusal's: :user_only, :permit_wide,
      #   :permit or :spend
      attr_reader :reason

      def initialize(reason, pending:, strategy:)
        @reason = reason
        @pending = pending
        @strategy = strategy
        super("a parent may not pick that option here (#{reason})")
      end

      # The line for the parent (ParentPolicy.message).
      # @param typed [Boolean] typed at a terminal's ? prompt
      def detail(typed: false)
        Guardrails::ParentPolicy.message(reason, pending: @pending, strategy: @strategy, typed: typed)
      end
    end

    # Raised by #cancel for a standing question (#post): its poster closes
    # it, an answer settles it. Transports map it to 409 not_dismissable.
    class NotDismissable < StandardError; end

    # A step-limit question's options (kind "continue").
    CONTINUE_KIND = "continue"
    CONTINUE_OPTION = "Continue"

    # Seconds between two looks of an open question's watch (#open_question).
    WATCH_INTERVAL = 0.5

    DISMISSED_NOTE = "The user dismissed the question without answering. Don't do what you asked about, " \
                     "or anything else that changes files or state. Finish your reply with what you found " \
                     "and what you would do, and wait."

    # The cancel reason of a question no one could answer: a
    # --non-interactive run has no one to ask (TerminalUI).
    UNANSWERABLE_REASON = "non_interactive"
    UNANSWERABLE_NOTE = "No one could answer the question: this is a non-interactive run. Don't do what you " \
                        "asked about, or anything else that changes files or state. Finish your reply with " \
                        "what you found and what you would do."

    # What the model gets when nobody answered its question in time, and for
    # a later one of that turn, which was never shown.
    UNANSWERED_NOTE = "Nobody answered in time; the user may be away. Do not do what you asked about, or anything " \
                      "else that depends on the answer. Go on with work that does not need it, and end your reply " \
                      "with the question."
    NOT_ASKED_NOTE = "Nobody is answering in this turn, so the user was not asked. Do not do what you wanted to ask " \
                     "about, or anything else that depends on the answer. Go on with work that does not need it, and " \
                     "end your reply with the question."

    # The end of a question that never opened: asked while the worker leaves,
    # or by the thread that already waits on the open one.
    LEFT_REASON = "worker_left"
    NESTED_REASON = "nested"
    # The cancel reason of an open question whose asking thread was killed.
    ASKER_GONE_REASON = "asker_gone"

    # A waiting question looks this often for a Stop and at its limit.
    LOOK_INTERVAL = 0.2

    # An approval in line this long tells the owner so, once: the turn stands
    # still, and nothing else says what for.
    LINE_NOTICE_AFTER = 1.0
    LINE_NOTICE = "An approval is waiting. It shows once the open question is answered."

    # @param session           [#call] → Session, nil
    # @param state_dir         [#call] → String, the session's state dir
    # @param emit              [#call] (event) → emits an event to the turn sink + observers
    # @param cancel_controller [#call] → CancellationController, nil: what stops the calling
    #   thread's question (the running turn's; an init task's own on its thread)
    # @param interface         [#call] → Symbol, the Engine's interface
    # @param user_input        [#call] (session_id) → a human answered (ArchiveStore)
    # @param notify            [#call] (text) → a line to the user
    # @param turn_id           [#call] → String, nil: the running turn's id
    # @param person_waiting    [#call] → Boolean: a person's message waits for the turn (Engine#input_waiting?)
    # @param closed            [#call] (fields, result, turn_id) → a blocking question closed:
    #   its fields, #open_question's result (nil: it raised) and the turn it was asked in
    # @param clock             [#call] → monotonic seconds
    def initialize(session:, state_dir:, emit:, cancel_controller:, interface:, user_input:, notify: ->(_text) {},
                   turn_id: -> {}, person_waiting: -> { false }, closed: ->(*) {},
                   clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @session_lookup = session
      @state_dir_lookup = state_dir
      @emit = emit
      @cancel_controller_lookup = cancel_controller
      @interface_lookup = interface
      @user_input = user_input
      @notify = notify
      @turn_id_lookup = turn_id
      @person_waiting = person_waiting
      @closed = closed
      @clock = clock
      # A Monitor: re-entered by the specs from the same thread.
      @lock = Monitor.new
      @cv = @lock.new_cond
      # The open question (PendingQuestion), nil with none; replaced, never
      # changed in place (#annotate, #cancel make a new one with #with).
      @pending = nil
      @answer = nil
      # Why the open question was cancelled (#cancel), for the sync path.
      @cancel_reason = nil
      @sync_handler = nil
      # The standing question while it is @pending: {id:, fields:,
      # on_answer:, on_superseded_close:}; @shelved, one superseded by (or
      # posted during) another question, offered again when that closes.
      @standing = nil
      @shelved = nil
      # The thread whose #open_question has the floor, from before its
      # question opens until its close is announced; the threads in line for
      # it, first come first; those announcing a change made without it (a
      # standing question, a cancel): nobody takes the floor meanwhile.
      @floor = nil
      @line = []
      @announcing = []
      @left = false
      # The turn in which a question ended unanswered: its later ones with a
      # limit aren't opened (#nobody_answers?), until somebody is there.
      @unanswered_turn = nil
      # The id of the last question shown that ended so (#unanswered?).
      @unanswered_id = nil
    end

    # Whether question +id+ closed because nobody answered it (the last one
    # that did: a parent's relay asks within a second).
    def unanswered?(id) = @lock.synchronize { !@unanswered_id.nil? && @unanswered_id == id.to_s }

    # What a parent's relay gets for +id+ when it is no longer pending (409).
    # @return [Hash]
    def not_pending_body(id)
      { error: "question_not_pending", detail: "no pending question #{id}", unanswered: unanswered?(id) || nil }.compact
    end

    # @return [Integer] how many questions wait for the open one to close
    def waiting = @lock.synchronize { @line.size }

    # The worker leaves: from now on no question opens (a waiting or a new
    # one ends, reason "worker_left") and no standing one is posted or offered
    # again, as nobody will be there to answer it. The open one is left as it is.
    def leave
      @lock.synchronize do
        @left = true
        @shelved = nil
        @cv.broadcast
      end
    end

    # Somebody is there (a person's message came in): the running turn's
    # next questions are shown again after one that nobody answered.
    def person_here
      @lock.synchronize { somebody_there(person: true) }
    end

    # @return [PendingQuestion, nil] the question pending now (a value: it
    #   never changes once read)
    def pending
      @lock.synchronize { @pending }
    end

    # Ask the model's question (ask_user_question): the tool host's
    # Services#question_handler, called on the turn thread with the payload
    # Tools::AskUserQuestion.validate made. Opens it (#open_question) and
    # returns the answer as JSON for the tool result.
    # @param payload [Hash] {question:, options:, header:, multi_select:, allow_freeform:},
    #   refs: (the asking step's, QuestionAsked) when it has any, and
    #   closes_after: (minutes, UnansweredLimit)
    # @return [String] normalized answer JSON
    def request(payload)
      result = open_question(payload.slice(:question, :options, :header, :refs, :closes_after)
                                    .merge(multi_select: !!payload[:multi_select], allow_freeform: !!payload[:allow_freeform]))
      # Dismissed (the card's dismiss, Esc): an answer of its own, not a
      # tool failure the model learns to avoid the tool from.
      if result.is_a?(Hash) && result[:error] == "no answer"
        note = result[:reason] == UNANSWERABLE_REASON ? UNANSWERABLE_NOTE : DISMISSED_NOTE
        result = { dismissed: true, id: result[:id], note: note }
      elsif result.is_a?(Hash) && result[:reason] == UnansweredLimit::REASON
        result = { unanswered: true, id: result[:id], note: result[:id] ? UNANSWERED_NOTE : NOT_ASKED_NOTE }.compact
      end
      # Who answered is for the relay, not the model's tool result.
      result = result.to_h.except(:by) if result.is_a?(QuestionAnswer)
      result.is_a?(String) ? result : JSON.generate(result)
    end

    # Open a question for the UIs and wait for its answer. Emits
    # :question_requested, persists it to the session, and BLOCKS until
    # answer / cancel wakes it (or the turn is cancelled). While another
    # question is open it waits for that one to close first; one that ends
    # in line was never shown: {error: "cancelled", reason:} with no id.
    # One with closes_after: (minutes) ends by itself, reason "unanswered",
    # when nobody answers it in time: open, or in line (its time starts
    # again when it opens). After that the turn's later ones with a limit
    # end the same way at once, never shown (#nobody_answers?).
    # The fields become the PendingQuestion as given (no cleaning): any of
    # its members (kind:, approval:, …); a key it doesn't have raises
    # ArgumentError.
    # @param fields [Hash] question:, options:, header:, multi_select:, allow_freeform:, …
    # @param watch [#call, nil] asked every WATCH_INTERVAL seconds while the
    #   question waits (outside the lock): a String closes the question with
    #   that reason, announced and returned as a cancel; nil keeps waiting.
    #   An answer or a Stop that came first wins. Asked in line too; not on the
    #   sync-handler path once the question is open.
    # @param counts [Boolean] false: closes_after: isn't its turn's limit (a
    #   relayed card's, from its child), so it always shows, and its end
    #   leaves the turn's later questions alone
    # @return [QuestionAnswer, Hash, String] the answer, or {error:, …}; a
    #   String when a sync handler returned text itself
    def open_question(fields, watch: nil, counts: true)
      turn_id = @turn_id_lookup.call
      result = open_and_wait(fields, watch, counts)
    ensure
      @closed.call(fields, result, turn_id)
    end

    private def open_and_wait(fields, watch, counts)
      # The turn it is asked in: that one's Stop ends it, also when the turn
      # is gone before this thread looks again.
      asker = Asker.new(fields: fields, watch: watch, controller: cancel_controller, turn: (@turn_id_lookup.call if counts && fields[:closes_after]))
      ended = nobody_answers?(asker) ? UnansweredLimit::REASON : take_floor(asker)
      return { error: "cancelled", reason: ended } if ended
      # Again with the floor: the question it waited for may have ended so.
      return { error: "cancelled", reason: UnansweredLimit::REASON } if nobody_answers?(asker)

      ask(asker)
    ensure
      # A nested ask leaves the floor to the question it was asked in.
      yield_floor unless ended
      offer_shelved
    end

    # Publish a standing question: pending (saved, announced with
    # standing: true) without blocking anyone. An answer to it is checked
    # as any other and handed to +on_answer+ (answer, client_id:) on the
    # answering thread, after it is cleared and :question_answered is out.
    # Posted while another question is open, it waits for that one to
    # close (as a superseded one does). A standing one already up is
    # replaced (withdrawn, reason "replaced").
    # @param fields [Hash] as for #open_question
    # @param on_answer [#call] (answer [QuestionAnswer], client_id:)
    # @param on_superseded_close [#call, nil] called when a question that
    #   superseded it closes (its poster posts it again if it still
    #   stands); nil: posted again as it was
    # @return [PendingQuestion, nil] the pending question; nil when it waits
    #   for another, or the worker leaves
    def post(fields, on_answer:, on_superseded_close: nil)
      standing = { fields: fields, on_answer: on_answer, on_superseded_close: on_superseded_close }
      up = @lock.synchronize do
        next if @left

        # One in line, with nobody on the floor, takes its place when it opens.
        @floor ? (@shelved = standing) && nil : @announcing << Thread.current
      end
      return nil unless up

      announced do
        withdraw("replaced")
        publish(fields, standing: standing)
      end
    end

    # Withdraw the standing question (its poster's close: the offer went,
    # was answered by a command, the worker leaves), announced as
    # :question_cancelled with +reason+. A shelved one just goes.
    # @param id [String, nil] only this one
    # @return [Boolean] whether one was pending
    def withdraw(reason, id: nil)
      withdrawn = @lock.synchronize do
        @shelved = nil if id.nil?
        standing = @standing
        next nil unless standing && @pending && @pending.id == standing[:id]
        next nil if id && standing[:id].to_s != id.to_s

        @standing = nil
        @pending = nil
        @announcing << Thread.current
        standing[:id]
      end
      return false unless withdrawn

      announced do
        clear_saved_question
        emit({ type: :question_cancelled, id: withdrawn, reason: reason.to_s })
      end
      true
    end

    private def ask(asker)
      pending = publish(asker.fields)
      id = pending.id

      # If a synchronous UI handler is registered (TUI), invoke it inline on the
      # SAME thread that called request_question (a --non-interactive run's
      # TerminalUI thread is the turn thread — no second thread exists to answer). This avoids deadlock.
      # This path is TUI-specific but the surrounding emit/clear is generic, so
      # any future UI that registers a sync handler gets the same guarantee.
      if @sync_handler
        begin
          sync_res = @sync_handler.call(pending.to_h)
          # Handler may have called answer_question or returned a hash/string.
          # Decided under the lock; saved and announced after it (never emit
          # holding the question lock: a snapshot holds the event lock and
          # then reads #pending).
          ans = @lock.synchronize do
            if @answer
              @pending = nil
              @answer
            elsif sync_res.is_a?(Hash) && sync_res[:selected]
              # Treat returned hash as answer (handler rendered and parsed)
              @answer = QuestionAnswer.new(id: id.to_s, selected: Array(sync_res[:selected]),
                                           freeform: sync_res[:freeform],
                                           selected_indices: Array(sync_res[:selected_indices]))
              @pending = nil
              @answer
            end
          end
          if ans
            clear_saved_question
            emit({ type: :question_answered, id: id, answer: ans.to_h })
            return ans
          end
          if sync_res.is_a?(String) && !sync_res.strip.empty?
            # The handler's text is the answer: nothing stays pending, and
            # every UI hears it was answered (the text as its freeform).
            @lock.synchronize { @pending = nil }
            clear_saved_question
            emit({ type: :question_answered, id: id,
                   answer: { id: id.to_s, selected: [], freeform: sync_res.strip, selected_indices: [] } })
            return sync_res
          end
        rescue StandardError => e
          Log.warn(:turn, "question_handler_failed", echo: "[ask_user_question] sync handler failed: #{e.message}", error: e.class.name)
        end
        # Sync handler existed but did not produce an answer — do not deadlock on
        # CV (no cross-thread answerer exists for synchronous UIs). Clear pending
        # and return an error so the model can fallback to plain text. Generic
        # observers will discard the stale question_requested via staleness check.
        reason = @lock.synchronize do
          @pending = nil
          @cancel_reason
        end
        clear_saved_question
        return { error: "no answer", detail: "handler failed to capture selection", id: id, reason: reason }.compact
      end

      # Block until answered/cancelled (cross-thread path: WEB/Bridge/background worker)
      limit = countdown(asker)
      closed_reason = wait_for_answer(asker, limit)
      answer = nil
      cancelled_reason = nil
      @lock.synchronize do
        answer = @answer
        cancelled_reason = closed_reason || stop_reason(asker.controller) if answer.nil?
        @pending = nil
      end
      # Saved and announced outside the question lock (see the sync path).
      clear_saved_question
      if cancelled_reason
        waited = { kind: pending.kind, waited_s: limit.waited.round } if cancelled_reason == UnansweredLimit::REASON
        emit({ type: :question_cancelled, id: id, reason: cancelled_reason, **waited.to_h })
        return { error: "cancelled", reason: cancelled_reason, id: id }
      end

      if answer
        emit({ type: :question_answered, id: id, answer: answer.to_h })
        answer
      else
        { error: "no answer", id: id }
      end
    end

    # Answer the pending question (called from UI thread).
    # @param id [String] pending id
    # @param selected [Array<String>] values/labels
    # @param freeform [String, nil]
    # @param client_id [String, nil] who answers
    # @param parent_agent [Boolean, nil] the answer is a parent agent's, so
    #   it is held to Guardrails::ParentPolicy and doesn't
    #   bring the session back to the lists; nil: chi answer's client id says so
    # @return [QuestionAnswer] the answer; a parent agent's carries by: "parent_agent"
    # @raise [NotPending, ArgumentError, Refused]
    def answer(id:, selected:, freeform: nil, client_id: nil, parent_agent: nil)
      sel = Array(selected).map { |v| v.to_s.strip }.reject(&:empty?)
      fm = freeform.to_s.strip
      fm = nil if fm.empty?
      parent_agent = client_id.to_s == ClientId::CLI_ANSWER if parent_agent.nil?
      # Read before the lock (config may touch the disk); this worker's own
      # config.yml, tightened by its session's own parent_answers.
      strategy = Guardrails::ParentPolicy.for_session(@session_lookup.call) if parent_agent
      standing = nil
      answer = @lock.synchronize do
        pending = @pending
        raise NotPending, "no pending question" unless pending
        raise NotPending, "id mismatch" unless pending.id.to_s == id.to_s
        # First responder wins: after the first answer the turn thread clears
        # @pending in a later lock block, so a second UI's answer can
        # land in between and must not overwrite the first.
        raise NotPending, "question already answered" if @answer
        raise NotPending, "question #{pending.status}" unless pending.status.to_s == "pending"

        answer = validated_answer(pending, sel, fm, parent_agent: parent_agent, strategy: strategy)
        somebody_there(person: !parent_agent)

        if @standing
          # No waiter: cleared here, so a second answer finds none.
          standing = @standing
          @standing = nil
          @pending = nil
          @announcing << Thread.current
        else
          @answer = answer
          @cv.broadcast
        end
        answer
      end
      settle_standing(standing, answer, client_id) if standing
      # A human answered: the session is back in the lists (ArchiveStore).
      @user_input.call(session&.id) unless parent_agent
      answer
    end

    # Mark the pending question as relayed to a parent session's user, or
    # clear the mark (relayed_to: nil): saved with it and announced as
    # :question_relay, so every UI shows where else it can be answered. Under
    # the question lock, so the save never lands after the turn thread
    # cleared the question.
    # @param relayed_to [Hash, nil] {parent_id:, parent_short:, relay_id:}
    # @param reason [String, nil] why a mark was cleared (parent_gone, …)
    # @return [Boolean] false when +id+ isn't the question pending now
    def annotate(id, relayed_to:, reason: nil)
      marked = @lock.synchronize do
        pending = @pending
        next nil unless pending && pending.id.to_s == id.to_s
        next nil if @answer || pending.status.to_s != "pending"

        @pending = pending = pending.with(relayed_to: relayed_to)
        if session
          session.pending_question = pending
          save_session(session)
        end
        pending.id
      end
      return false unless marked

      emit({ type: :question_relay, id: marked, relayed_to: relayed_to, reason: reason }.compact.merge(relayed_to: relayed_to))
      true
    end

    attr_writer :sync_handler

    # @return [Boolean] a sync handler answers inline (a --non-interactive run: no wait loop)
    def sync_handler? = !@sync_handler.nil?

    # Cancel the pending question (e.g. /cancel, a dismiss). Announces which
    # one, so every UI closes it; with none pending there is nothing to
    # announce. A question already answered (the turn thread hasn't taken the
    # answer yet) or already closed stays as it is: the first responder wins.
    # @param id [String, nil] cancel only this question (a UI's dismiss
    #   names the one it showed)
    # @param parent_agent [Boolean] the dismiss is chi answer's, not a person's
    # @return [Boolean] whether it was cancelled (true with none pending and
    #   no id, as before)
    # @raise [NotDismissable] +id+ names a standing question (#post)
    def cancel(reason = "user", id: nil, parent_agent: false)
      cancelled_id = @lock.synchronize do
        pending = @pending
        next unless pending
        next if id && pending.id.to_s != id.to_s
        next if @answer || pending.status.to_s != "pending"
        # Its poster closes it; nothing waits on a cancel.
        raise NotDismissable, "answer #{Array(pending.options).join(" or ")}" if @standing && id
        next if @standing

        @pending = pending.with(status: "cancelled")
        @cancel_reason = reason.to_s
        # A UI dismissed the card it showed: somebody is there.
        somebody_there(person: !parent_agent) if id
        @announcing << Thread.current
        @cv.broadcast
        pending.id
      end
      return id.nil? && self.pending.nil? unless cancelled_id

      announced { emit({ type: :question_cancelled, id: cancelled_id, reason: reason.to_s }) } rescue nil
      true
    end

    # A question through the question flow (the one-shot's sync handler,
    # attached TUI, web), single-select, kind "hook". A --non-interactive run has no one
    # to ask: nil at once. Anything but an answer (a sync handler's text, no
    # answer, cancelled) is nil too.
    # @param asked [HookQuestion] its effects (label => effect for a parent
    #   agent's answer, Guardrails::ParentPolicy; a label left out is
    #   "answer") become the pending question's per-option tags. A label
    #   the options don't have, or an effect it doesn't know, makes the ask
    #   invalid (nil, warned), like bad options.
    # @return [Hash, nil] {selected:, freeform:, selected_indices:} (a plain
    #   Hash: the bundle boundary)
    def ask_for_hook(asked)
      return nil if @interface_lookup.call == :non_interactive

      hook = asked.hook.to_s
      opts = Tools::AskUserQuestion.normalize_options(asked.options)
      unless opts
        Log.warn(:hooks, "ask_user_invalid", echo: "[samagotchi:hooks] #{hook} asked with invalid options (2-8 strings)", hook: hook)
        return nil
      end
      tags = Guardrails::ParentPolicy.option_tags(opts, asked.effects)
      if tags == false
        Log.warn(:hooks, "ask_user_invalid",
                 echo: "[samagotchi:hooks] #{hook} asked with invalid effects (option label => " \
                       "#{Guardrails::ParentPolicy::EFFECTS.join("|")})", hook: hook)
        return nil
      end

      fields = { question: asked.question.to_s, options: opts, header: asked.header, multi_select: false,
                 allow_freeform: !!asked.allow_freeform, effects: tags, kind: "hook", hook: hook }.compact
      answer = open_question(fields)
      return nil unless answer.is_a?(QuestionAnswer)

      { selected: answer.selected, freeform: answer.freeform, selected_indices: answer.selected_indices }
    end

    private

    # Who opens a question: its fields, its watch, what stops it (the turn's
    # controller), and for one with a limit the id of the turn it is asked in.
    Asker = Data.define(:fields, :watch, :controller, :turn) do
      def kind = fields[:kind]
    end
    private_constant :Asker

    # Whether +asker+'s question has a limit and one of its turn already ended
    # unanswered, so it isn't shown. Not while a person's message waits.
    def nobody_answers?(asker)
      return false if asker.turn.nil? || @lock.synchronize { @unanswered_turn != asker.turn } || @person_waiting.call

      Log.info(:turn, "question_not_opened", kind: asker.kind, reason: UnansweredLimit::REASON)
      true
    end

    # A card was answered or dismissed, or a person wrote: the running turn's
    # next questions are shown again. A person also ends the session's mark,
    # so its later automatic turns have no limit (UnansweredLimit.mark); the
    # running turn keeps its own. Under the question lock: the question's
    # next save has it.
    def somebody_there(person:)
      @unanswered_turn = nil
      session.unattended = nil if person && session
    end

    # Its question ended unanswered. Under the question lock.
    def mark_unanswered(asker)
      @unanswered_turn = asker.turn if asker.turn
    end

    def countdown(asker) = UnansweredLimit::Countdown.new(asker.fields[:closes_after], clock: @clock)

    # Make +fields+ the pending question: set under the lock, saved to the
    # session file (the web's stub, a resume, the lists) and announced as
    # :question_requested to every UI. Observers that stash the event (e.g.
    # TerminalUI handle_question_event) discard it as stale if a sync
    # handler answers and clears it first (drain_pending_question?).
    # The event carries it as a Hash (PendingQuestion#to_h), as every UI
    # and the Bridge's stream read it.
    # @return [PendingQuestion] the pending question
    # @param standing [Hash, nil] a standing question's record (#post)
    def publish(fields, standing: nil)
      pending = PendingQuestion.new(id: SecureRandom.uuid, **fields, status: "pending", created_at: Time.now.iso8601(3))
      @lock.synchronize do
        @pending = pending
        @answer = nil
        @cancel_reason = nil
        @standing = standing&.merge(id: pending.id)
      end
      if session
        session.pending_question = pending
        save_session(session)
      end
      event = { type: :question_requested, pending_question: pending.to_h }
      event[:standing] = true if standing
      emit(event)
      pending
    end

    # Wait in line until this thread may open its question, then have the
    # floor (#yield_floor gives it back). A standing question gives way in the
    # same step: withdrawn, reason "superseded", shelved until the line is empty.
    # @return [String, nil] why it ended in line instead; nil: it has the floor
    def take_floor(asker)
      me = Thread.current
      limit = countdown(asker)
      standing = nil
      behind = @lock.synchronize do
        next :self if @floor.equal?(me)

        @line << me
        @pending&.id || true unless floor_free?
      end
      if behind == :self
        Log.warn(:turn, "question_nested", kind: asker.kind)
        return NESTED_REASON
      end
      Log.info(:turn, "question_in_line", kind: asker.kind, behind: behind) if behind

      ended = poll(line_watch(asker)) do
        next LEFT_REASON if @left

        # Checked first: a stopped question shows no card. One that needn't
        # wait opens (and closes at once) as it always did.
        stopped = behind && stop_reason(asker.controller)
        next stopped if stopped

        if floor_free?
          @floor = me
          standing = shelve_standing
          next :floor
        end
        next unless limit.over?

        mark_unanswered(asker)
        UnansweredLimit::REASON
      end
      Log.info(:turn, "question_left_line", kind: asker.kind, reason: ended) unless ended == :floor
      if standing
        clear_saved_question
        emit({ type: :question_cancelled, id: standing, reason: "superseded" })
      end
      ended unless ended == :floor
    ensure
      @lock.synchronize do
        # Out of line (also when killed there): the next one may go.
        @line.delete(me)
        @cv.broadcast
      end
    end

    # The watch of a question in line; an approval's also tells the owner once
    # that it waits, after LINE_NOTICE_AFTER.
    def line_watch(asker)
      watch = asker.watch
      return watch unless asker.kind == Guardrails::Approval::KIND

      due = monotonic + LINE_NOTICE_AFTER
      lambda do
        if due && monotonic >= due
          due = nil
          Degrade.call(:turn, "question_line_notice_failed") { @notify.call(LINE_NOTICE) }
        end
        watch&.call
      end
    end

    # Whether this thread may open its question: nobody has the floor, it is
    # the first in line, and no close is still being announced. Under the
    # question lock.
    def floor_free?
      @floor.nil? && @line.first.equal?(Thread.current) && announcements_out?
    end

    # Whether no other thread is still announcing. One that waits in line (a
    # listener of its announcement asked a question) doesn't count: it can't
    # finish before the threads that would wait for it. Under the question lock.
    def announcements_out?
      @announcing.all? { |thread| thread.equal?(Thread.current) || @line.include?(thread) }
    end

    # The question closed and was announced; one whose thread was killed
    # closes here. Not while the worker leaves: a save then could write over
    # a stop's status, and the next worker drops the question.
    def yield_floor
      mine, left_open = @lock.synchronize { [@floor.equal?(Thread.current), (@pending unless @left)] }
      if mine && left_open
        clear_saved_question
        emit({ type: :question_cancelled, id: left_open.id, reason: ASKER_GONE_REASON }) if left_open.status == "pending"
      end
    ensure
      @lock.synchronize do
        next unless mine

        # A dismiss still being announced goes out before what comes next.
        @cv.wait(0.2) until announcements_out?
        @pending = nil
        @floor = nil
        @cv.broadcast
      end
    end

    # Save and announce a change this thread made (and joined @announcing
    # for, in the same step of the lock) without the floor: the next question
    # opens after it, so no UI closes a new card on an old one's end.
    def announced
      yield
    ensure
      @lock.synchronize do
        mine = @announcing.rindex(Thread.current)
        @announcing.delete_at(mine) if mine
        @cv.broadcast
      end
    end

    # The standing question, if one is up, goes on the shelf. Under the lock.
    # @return [String, nil] its id
    def shelve_standing
      return nil unless @standing

      @shelved = @standing
      @standing = nil
      @pending = nil
      @shelved[:id]
    end

    # The question that superseded a standing one closed, and none waits:
    # offer it again.
    def offer_shelved
      shelved = @lock.synchronize do
        next nil if @floor || @line.any? || @pending || @shelved.nil?

        @shelved.tap { @shelved = nil }
      end
      return unless shelved

      if shelved[:on_superseded_close]
        shelved[:on_superseded_close].call
      else
        post(shelved[:fields], on_answer: shelved[:on_answer])
      end
    rescue StandardError => e
      Log.warn(:turn, "standing_question_repost_failed", error: e.class.name, message: e.message)
    end

    # A standing question's answer: cleared from the file, announced, then
    # handed to its poster with who answered.
    def settle_standing(standing, answer, client_id)
      announced do
        clear_saved_question
        emit({ type: :question_answered, id: answer.id, answer: answer.to_h })
      end
      standing[:on_answer].call(answer, client_id: client_id)
    rescue StandardError => e
      Log.warn(:turn, "standing_answer_failed", error: e.class.name, message: e.message)
    end

    # An answer to +pending+, checked: the selections are its options (value
    # == label in v1), one for a single-select, one or a text when required,
    # and a parent agent's within its strategy (ParentPolicy). Under the
    # question lock: checked against the question pending now.
    # @return [QuestionAnswer]
    # @raise [ArgumentError, Refused]
    def validated_answer(pending, sel, fm, parent_agent:, strategy:)
      opts = Array(pending.options)
      invalid = sel.reject { |v| opts.include?(v) }
      raise ArgumentError, "invalid selection: #{invalid.join(", ")} (valid: #{opts.join(", ")})" unless invalid.empty?
      raise ArgumentError, "single-select question: got #{sel.size} selections" if !pending.multi_select && sel.size > 1
      raise ArgumentError, "selection required" if pending.multi_select == false && sel.empty? && fm.nil?

      indices = sel.map { |v| opts.index(v) }
      # By index, as the effects (and Approval.settle) read it.
      if strategy
        reason = Guardrails::ParentPolicy.refusal(pending, indices, strategy: strategy)
        raise Refused.new(reason, pending: pending, strategy: strategy) if reason
      end
      QuestionAnswer.new(id: pending.id.to_s, selected: sel, freeform: fm, selected_indices: indices.compact,
                         by: parent_agent ? "parent_agent" : nil)
    end

    # Wait until the question is answered, cancelled or closed: by its watch,
    # or by its +limit+ (UnansweredLimit::Countdown). Decided under the lock:
    # an answer first, then a Stop, then these.
    # @return [String, nil] the close reason
    def wait_for_answer(asker, limit)
      loop do
        reason = poll(asker.watch) do
          next :done if over?(asker)

          UnansweredLimit::REASON if limit.over?
        end
        return nil if reason == :done

        closed = @lock.synchronize do
          next false if over?(asker)

          if reason == UnansweredLimit::REASON
            mark_unanswered(asker)
            @unanswered_id = @pending.id.to_s
          end
          @pending = @pending.with(status: "cancelled")
          true
        end
        return reason if closed
      end
    end

    # Whether the open question needs no close: answered, cancelled, or its
    # asker stopped. Under the question lock.
    def over?(asker)
      @answer || @pending.nil? || @pending.status != "pending" || stop_reason(asker.controller)
    end

    # Look, under the question lock, until the block gives something, or
    # +watch+ (asked every WATCH_INTERVAL seconds, outside the lock) gives a
    # reason. A change wakes it; a Stop is seen within LOOK_INTERVAL.
    # @return [Object] what the block gave, or the watch's reason
    def poll(watch)
      next_watch = monotonic + WATCH_INTERVAL
      loop do
        found = @lock.synchronize do
          yield || begin
            @cv.wait((watch ? next_watch - monotonic : LOOK_INTERVAL).clamp(0.0, LOOK_INTERVAL))
            nil
          end
        end
        return found if found
        next unless watch && monotonic >= next_watch

        next_watch = monotonic + WATCH_INTERVAL
        reason = run_watch(watch)
        return reason if reason
      end
    end

    # Why this question's asker was stopped: by the turn it was asked in, or
    # the one that runs now.
    # @return [String, nil]
    def stop_reason(controller)
      stopped = [controller, cancel_controller].compact.find(&:cancelled?)
      stopped.reason.to_s if stopped
    end

    # The watch's close reason; one that raises closes nothing.
    def run_watch(watch)
      reason = watch.call
      reason&.to_s
    rescue StandardError => e
      Log.warn(:turn, "question_watch_failed", error: e.class.name, message: e.message)
      nil
    end

    def monotonic = @clock.call

    def session = @session_lookup.call
    def state_dir = @state_dir_lookup.call
    def cancel_controller = @cancel_controller_lookup.call
    def emit(event) = @emit.call(event)

    def save_session(session)
      session.save(state_dir: state_dir)
    rescue StandardError => e
      Log.warn(:turn, "question_save_failed", sid: session.id, error: e.class.name, msg: e.message.to_s[0, 200])
      nil
    end

    # The session file no longer holds a pending question.
    def clear_saved_question
      return unless session

      session.pending_question = nil
      save_session(session)
    end
  end
end
