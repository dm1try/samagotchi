# frozen_string_literal: true

require_relative "../session"
require_relative "../session_inbox"
require_relative "../turn_checkpoint"
require_relative "../continue_offer"
require_relative "../speaker"
require_relative "liveness"

module Samagotchi
  module ReplyWait
    # One ReplyWait.call: what the wait learned so far (the turn's input
    # claimed, its turn seen running, any turn seen running, the worker
    # gone since) and one look at the session per poll. Each check returns
    # a Result that ends the wait, or nil to go on, in the order #look runs
    # them. ReplyWait.call's parameters say what each means.
    class Poll
      def initialize(id, state_dir:, cursor:, timeout:, poll_interval:, cancelled:, baseline:, owner_grace:, interject:,
                     turn:, queued:, ended_before:, message_waiting: -> { false })
        @id = id
        @state_dir = state_dir
        @cursor = cursor
        @poll_interval = poll_interval
        @cancelled = cancelled
        @message_waiting = message_waiting
        @baseline = baseline
        @owner_grace = owner_grace
        @interject = interject
        @ended_before = ended_before
        @deadline = timeout && (ReplyWait.monotonic + timeout.to_f)
        @turn = turn.to_s.empty? ? nil : turn.to_s
        @session_dir = Session.session_dir(id, state_dir: state_dir)
        # Whether the turn's input file has been taken (latched): looked at
        # before each load, so a running session seen after it is that turn
        # or a later one, never the turn that ran when the message was sent.
        @claimed = false
        # Its input runs a turn of its own (a queue, images: +queued+, or
        # seen waiting as one): never merged into another turn.
        @own_turn_input = queued
        # The turn was seen running (its mark's id), and last_turn's
        # ended_at then: a later end that isn't its is a turn after it.
        @seen_own = false
        @own_base = nil
        @seen_running = false
        # A turn seen running with its checkpoint mark (a wait with no
        # turn:; RunningLook), so its settle by a next worker
        # (#settled_running) tells from a turn that ended or an input that
        # runs next.
        @running_look = nil
        @gone_since = nil
        # KnownInput's record of the turn, once a look found it.
        @taken = nil
        # Whether the session shows an error from before the wait
        # (#old_error?); nil before the first look.
        @old_error = nil
      end

      # @return [Result]
      def run
        loop do
          result = look
          return result if result

          if @interject
            started = ReplyWait.monotonic
            @interject.call
            @deadline += ReplyWait.monotonic - started if @deadline
            next if @cancelled.call
          end
          sleep(@poll_interval)
        end
      end

      private

      # One poll: the input file, then the session as loaded now.
      # @return [Result, nil]
      def look
        # First: a drain claims the input, then writes its merge record, then
        # this one. So with it here the two looks below find what it became:
        # read after them, a merge in between would pass for a turn that ended.
        @taken ||= taken_record
        look_at_input
        # Before the load: the turn it names began before what the load sees.
        merge = merge_record
        session = Session.load(@id, state_dir: @state_dir)
        # Who runs it, read once for this look's checks.
        @live = Liveness.new(@id, state_dir: @state_dir)
        if (result = removed(session))
          return result
        end

        note_own_running(session)
        follow_merge(session, merge)
        reply(session) || settled_turn(session) || status_end(session) || question(session) || held(session) || canceled ||
          ended_before_reply(session) || ended_before_turn(session) || turn_end(session) || owner_gone(session) ||
          message_waiting || timed_out
      end

      def taken_record = @turn && KnownInput.record(@session_dir, @turn)&.then { |record| record if record.turn? }

      def look_at_input
        return unless @turn && !@claimed

        waiting = SessionInbox.waiting_input_data(@session_dir, @turn)
        # A participant's next-step message may go into their own running
        # turn (its author's), so it runs a turn of its own only when it
        # would wait even there.
        @own_turn_input ||= !waiting.nil? &&
                            SessionInbox.turn_end_data?(waiting, running_author: Speaker.sender_author(waiting["author"]))
        @participant_input ||= !waiting.nil? && Speaker.participant_author?(waiting["author"])
        @claimed = waiting.nil?
      end

      # Taken back before it ran (POST turn/dequeue): no turn will come. A
      # tombstone with the claimed file still there is a removal not done
      # yet (or one a turn's claim beat): looked at again next poll. One
      # whose turn ran anyway (its reply, or last_turn its own) is a stray:
      # a worker killed between the tombstone and the claim left it, or a
      # short turn won the claim and ended before the removal took it back.
      def removed(session)
        return nil unless @turn && @claimed && !@seen_own && SessionInbox.removed?(@session_dir, @turn)
        return nil if SessionInbox.claimed_input?(@session_dir, @turn) || turn_ran?(session)

        Result.new(status: :no_reply, outcome: "removed", session: session)
      end

      # Its turn ran, or a drain merged it (its merge record): a dequeue's
      # tombstone that lost the claim to the drain is a stray too.
      def turn_ran?(session)
        session.last_turn&.enqueued_id == @turn || !SessionInbox.reply_for(@session_dir, @turn).nil? ||
          !SessionInbox.merged_into(@session_dir, @turn).nil?
      end

      def note_own_running(session)
        return unless @turn && !@seen_own && own_running?(session)

        @seen_own = true
        @own_base = session.last_turn&.ended_at
      end

      # Taken but never run as a turn of its own: a running turn's drain
      # merged it as a steer, so that turn's reply (or question) is its
      # answer. The drain's merge record (SessionInbox.mark_merged) says
      # which turn: the wait is that turn's from here on, as if it had been
      # bound to it (#follow_into).
      def follow_merge(session, merge)
        follow_into(session, merge) if merge && may_follow?
      end

      def may_follow? = @turn && @claimed && !@seen_own && !@own_turn_input

      def merge_record = may_follow? ? SessionInbox.merged_into(@session_dir, @turn) : nil

      # Bound to the turn that took it, once (its own input ran as its own
      # turn). Not running in this look, which loaded after the record:
      # that turn is over (its end, its reply, its settle say how), and a
      # turn that ended after the merge with last_turn not its is past it
      # (#own_turn_end).
      def follow_into(session, merge)
        @turn = merge.into
        @own_turn_input = true
        @taken = nil
        note_own_running(session)
        @merged_at = merge.at unless @seen_own
      end

      def reply(session)
        reply = if @turn
                  ReplyWait.reply_for_turn(@id, state_dir: @state_dir, turn: @turn)
                else
                  ReplyWait.reply_past(@id, state_dir: @state_dir, cursor: @cursor)
                end
        return nil unless reply

        reply.session = ReplyWait.settled(session, @id, state_dir: @state_dir)
        reply
      end

      # Its worker died in it and the next one settled it, or an input
      # command finished without a turn. After the reply check: a worker
      # killed between writing the reply and its idle save left the reply.
      def settled_turn(session)
        settled = @turn && TurnCheckpoint.settled_turn(@session_dir, @turn)
        return nil unless settled

        Result.new(status: :no_reply, outcome: settled.outcome, session: session, origin: settled.origin,
                   **settled.stop_facts)
      end

      def status_end(session)
        return nil if old_error?(session)

        case session.status
        when Session::STATUS_ERROR then Result.new(status: :error, text: session.last_prompt.to_s.strip, session: session,
                                                   message_kept: message_kept(session))
        when Session::STATUS_STOPPED then Result.new(status: :stopped, session: session)
        end
      end

      # An earlier worker's error, there at the wait's first look, while the
      # worker that runs the message is on its way: that one settles it once
      # it holds the lock (StartupPart#settle_stale_status). It ends the
      # wait if that start dies; the new worker's own crash ends it too, the
      # same reason or not (Liveness#starting_after?).
      def old_error?(session)
        error = session.status == Session::STATUS_ERROR
        @old_error = error if @old_error.nil?
        @old_error &&= error && @live.starting_after?(session.updated_at)
      end

      # Read here, after the load that saw the end: a crashing worker queues
      # its first prompt before it marks the session (Worker#crashed), and
      # #look_at_input's read is from before the load.
      def message_kept(session) = ReplyWait.message_kept(session, @turn, session_dir: @session_dir)

      # Only a question a live worker holds waits for an answer (the lists'
      # rule): one a dead worker left waits for no one, and a one-turn chi run's is
      # answered there.
      def question(session)
        pending = session.pending_question
        return nil unless pending && !@baseline&.question?(pending.id) &&
                          (@turn.nil? || ReplyWait.own_question?(session, @turn, @claimed)) &&
                          session.waiting_question(live: worker_owned?)

        Result.new(status: :waiting_for_answer, question: pending, session: session)
      end

      # A worker holds the session's lock (a one-turn chi run's question is its own).
      def worker_owned? = @live.worker_owned?

      # A participant's turn its worker holds while the owner's Continue
      # offer stands (Worker#run_input_files): it waits for the owner's
      # answer to that question, whenever it was asked (the baseline's
      # question too). An owner's turn is never held: it drops the offer.
      def held(session)
        pending = session.pending_question
        return nil unless @participant_input && !@claimed && pending&.kind.to_s == ContinueOffer::KIND &&
                          session.waiting_question(live: worker_owned?)

        Result.new(status: :waiting_for_answer, question: pending, session: session)
      end

      def canceled = @cancelled.call ? Result.new(status: :canceled) : nil

      # A person's message waits for the caller's turn (call's
      # message_waiting:): after every outcome the child can arrive at (a
      # reply, a question, an end, a gone worker) and a cancel, before the
      # deadline. The child isn't touched.
      def message_waiting = @message_waiting.call ? Result.new(status: :message_waiting) : nil

      # The turn that ended before this wait (ended_before: chi send --wait
      # with no message, on a session that went idle in the gap between
      # waits): its last_turn still stands, the session is idle, so its end
      # is the answer, not a wait that times out "running" again. Its reply
      # file sorts at the cursor (the newest), not past it: it is the
      # turn's when it is at least as new as the turn's end (the worker
      # writes it after recording the ended_at), else the turn left no
      # reply and an earlier turn's file is not its.
      def ended_before_reply(session)
        return nil unless @ended_before && @turn.nil? && session.status == Session::STATUS_IDLE && baseline_end?(session)

        file = ReplyWait.newest_reply(@id, state_dir: @state_dir)
        path = File.join(ReplyWait.reply_dir(@id, state_dir: @state_dir), file) if file
        if file && ReplyWait.reply_is_turns?(path, session.last_turn.ended_at)
          reply = Result.new(status: :done, text: File.read(path), file: file)
          reply.session = ReplyWait.settled(session, @id, state_dir: @state_dir)
          return reply
        end

        ReplyWait.no_reply(session, @baseline, fresh: true)
      end

      # The same for a turn: wait whose turn is that last one (not running
      # again). The turn's own reply lookup (#reply) already found its file,
      # if one exists; without it the newest file is no fallback: it could
      # be another turn's.
      def ended_before_turn(session)
        return nil unless @ended_before && @turn && session.last_turn&.enqueued_id == @turn && !own_running?(session) &&
                          baseline_end?(session)

        ReplyWait.no_reply(session, @baseline, fresh: true)
      end

      def turn_end(session)
        return own_turn_end(session) if @turn

        if running?(session)
          @seen_running = true
          note_running(session)
          return nil
        end
        if (settled = settled_running(session))
          return settled
        end

        # It ran and is idle again with no new reply: canceled, failed or
        # empty. Before it was ever seen running, idle means a
        # file-delivered message its worker has not picked up yet. With a
        # baseline only a turn that ended since counts: a session left
        # running by a worker that died goes idle when the next worker
        # settles that turn (TurnCheckpoint.settle), before the sent
        # message's turn runs.
        return nil unless (@seen_running && @baseline.nil?) || ReplyWait.turn_ended_since?(session, @baseline)

        # The worker writes the reply before its idle save, so the read
        # above has it; one more look costs nothing should that change.
        ReplyWait.reply_past(@id, state_dir: @state_dir, cursor: @cursor)&.tap { |r| r.session = session } ||
          ReplyWait.no_reply(session, @baseline)
      end

      # Only the turn's own end: the session runs another turn when the
      # wait starts, and that one's end is not the answer. A last_turn with
      # its id is its end, even with a next queued turn running by now (the
      # look between the two missed the idle). Only an end after the
      # baseline: a continue offer answered from idle leaves the exhausted
      # turn's last_turn, with the same id, until the continue turn (or a
      # Stop) records its own.
      def own_turn_end(session)
        if session.last_turn&.enqueued_id == @turn && ReplyWait.ended_since_baseline?(session, @baseline)
          return ReplyWait.reply_for_turn(@id, state_dir: @state_dir, turn: @turn)&.tap { |r| r.session = session } ||
                 ReplyWait.no_reply(session, @baseline, fresh: true)
        end
        # Seen running, and now another turn runs or a later turn ended
        # while last_turn (looked at first) isn't its: lost (its worker
        # died), or it ended with no reply and a next turn ran and ended
        # between two looks. Waiting on would sit through those turns.
        return Result.new(status: :no_reply, session: session) if @seen_own && ReplyWait.past_own?(session, @turn, @own_base)
        # Its turn was saved before this look's load, and neither runs nor is
        # the last one: it ended with no reply and another turn ran since.
        if @taken && session.last_turn&.enqueued_id != @turn && !own_running?(session)
          return Result.new(status: :no_reply, outcome: ("failed" if @taken.restored), session: session)
        end
        return Result.new(status: :no_reply, session: session) if @merged_at && ReplyWait.ended_after?(session, @merged_at)

        nil
      end

      def note_running(session)
        return unless session.interrupted_turn

        @running_look = RunningLook.new(last_end: session.last_turn&.ended_at, claimed: claimed_names)
      end

      def claimed_names = SessionInbox.claimed_input_files(@session_dir).map { |path| File.basename(path) }.sort.freeze

      # The turn seen running is gone with no turn's end: its worker died
      # in it and the next one settled it (TurnCheckpoint.settle: idle, the
      # mark gone, last_turn left alone), which ends a wait for it (chi
      # send --wait with no message, a message merged into it as a steer)
      # as canceled, worker_stopped, rather than at the timeout. Not while
      # an input waits or a new one was claimed since (the sent message,
      # unmerged, runs as its own turn next: its end is the answer), nor
      # for a settle never seen running (a message sent to a session a dead
      # worker left running goes in after the settle).
      def settled_running(session)
        look = @running_look
        return nil unless look && session.status == Session::STATUS_IDLE && session.interrupted_turn.nil? &&
                          session.last_turn&.ended_at == look.last_end
        return nil unless SessionInbox.find_new_input_files(@session_dir).empty?
        return nil unless (claimed_names - look.claimed).empty?

        Result.new(status: :no_reply, outcome: "canceled", cancel_reason: TurnCheckpoint::WORKER_STOPPED, session: session)
      end

      def owner_gone(session)
        return nil unless @owner_grace

        if @live.owner? || @live.starting?
          @gone_since = nil
        elsif ReplyWait.monotonic - (@gone_since ||= ReplyWait.monotonic) > @owner_grace
          return Result.new(status: :worker_gone, session: session, message_kept: message_kept(session))
        end
        nil
      end

      def timed_out
        @deadline && ReplyWait.monotonic > @deadline ? Result.new(status: :timeout) : nil
      end

      # Whether the session's last turn is the one that had ended at the
      # baseline (its ended_at set and unchanged).
      def baseline_end?(session)
        ended = session.last_turn&.ended_at
        (!ended.to_s.empty? && @baseline&.ended_at?(ended)) || false
      end

      def running?(session) = session.status == Session::STATUS_RUNNING

      def own_running?(session) = running?(session) && session.interrupted_turn&.enqueued_id == @turn
    end
  end
end
