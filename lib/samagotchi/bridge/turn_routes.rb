# frozen_string_literal: true

require_relative "../command_intake"
require_relative "../delivery"
require_relative "../image_store"
require_relative "../known_input"
require_relative "../log"
require_relative "../participant_messages"
require_relative "../participants"
require_relative "../session_inbox"
require_relative "../speaker"
require_relative "../steer"
require_relative "../turn_anchors"
require_relative "../turn_origin"
require_relative "../turn_state"

module Samagotchi
  class Bridge
    # The turn routes: POST turn (queue a turn through the session's file IPC)
    # and POST turn/dequeue (take a queued one back), with the helpers only they
    # use (Bridge::ROUTES). Mixed into Bridge (#parse_json, #fetched,
    # #deadline_valid?, #expired?, #deadline_passed, #own_session?,
    # #command_registry, #session_dir, #queue_command_request, BAD_DEADLINE,
    # @accumulator, @event_log, @turn_state, @steer_cut, @engine, @on_command,
    # @on_input, @post_turn_mutex, @enqueued_requests, @session_id).
    #
    # An +enqueued_id+ this session had before (a line sent again: #known_input,
    # KnownInput) queues and announces nothing: 202 with the first ack, known:
    # true and what became of it (state), or 409 enqueued_id_conflict when it was
    # another text's. A command (#queue_command_request) the same.
    module TurnRoutes
      private

      # Queue a turn for this session through its file IPC (the worker polls
      # its input dir). Returns [headers, status, body]. Only this bridge's own
      # session: another id, in the path or the body, is refused as on every
      # other route.
      #
      # A +deadline+ (wall-clock epoch seconds; the client shares this machine's
      # clock) is when the client stops waiting (BridgeClient#post_turn): a turn
      # past it waited in the socket while this worker was frozen (a sleeping
      # Mac, SIGSTOP) and its client has given up on it, so it is dropped with
      # 408 deadline_passed (known to be not sent; a client that read no
      # answer says that it doesn't know: SessionManager::Arrival). It is checked with the event log held,
      # right before the write, so nothing that holds the log (an exit check)
      # can delay an accepted turn past it. No deadline (an older client): taken.
      def handle_post_turn(_session_id, body)
        parsed = parse_json(body)
        unless parsed.is_a?(Hash)
          return [{ "Allow" => "POST" }, 400, { error: "invalid_json" }]
        end

        sid = fetched(parsed, "session_id")
        prompt = fetched(parsed, "prompt")
        client_id = fetched(parsed, "client_id")
        # --no-interrupt: the turn runs with the raised iteration limit.
        no_interrupt = fetched(parsed, "no_interrupt") == true
        # Who wrote it when it isn't the owner (chi web stamps it from the
        # request's principal; the Bridge is loopback and trusts its caller).
        author = fetched(parsed, "author")
        author = nil unless author.is_a?(String) && !author.empty?
        # A Verify turn's claim, a Revise turn's draft. A participant's draft
        # is checked by chi web at the send and by the Engine at the stamp
        # (TurnStages::VerifyAnchors#revision_target, ParticipantRevise).
        anchors = TurnAnchors.from(parsed)
        if sid.to_s.strip.empty? || prompt.to_s.strip.empty?
          return [{ "Allow" => "POST" }, 400,
                  { error: "missing_fields", detail: "session_id and prompt are required" }]
        end
        return [{}, 404, { error: "unknown_session" }] unless own_session?(sid)

        images = ImageStore.check_refs(session_dir, fetched(parsed, "images"))
        return [{}, 400, { error: "bad_images", detail: images }] if images.is_a?(String)

        deadline = fetched(parsed, "deadline")
        return BAD_DEADLINE unless deadline_valid?(deadline)

        raw_delivery = fetched(parsed, "delivery")
        if (refused = Delivery.refusal(raw_delivery))
          return [{ "Allow" => "POST" }, 400, refused]
        end

        delivery = Delivery.parse(raw_delivery)
        # How many of a participant's turns may be running or waiting
        # (chi web's, from their grant: its queue limit plus the running one).
        pending_limit = nil
        if Speaker.participant_author?(author)
          # A participant's message never cuts, nor is a command or a shell
          # line: chi web refuses those first, and this is the worker's own
          # layer. It goes into a running turn only when that turn is theirs
          # (#enqueue_post_turn, under the event log), else it is a turn of
          # its own (D6).
          return participant_refused(sid, author, "command") if command_registry.command?(prompt.to_s)

          delivery = Delivery::NEXT_STEP if Delivery.cut?(delivery)
          pending_limit = fetched(parsed, "pending_limit")
          pending_limit = nil unless pending_limit.is_a?(Integer) && pending_limit.positive?
        end
        # A Verify or Revise turn is a turn of its own too (the worker holds
        # it for the turn's end, SessionInbox.turn_end_data?): never a cut,
        # and the ack and :turn_enqueued say it queues behind a running turn.
        delivery = Delivery::QUEUE unless anchors.empty?

        # A session command sent as a message (chi send -m "/model x", chi -p,
        # a UI whose command list lags) runs as the command, as typed in a
        # TUI; an unknown /word stays a prompt. Not with images: those are
        # for the model. Only from a sender that may send commands
        # (CommandIntake.allowed?: a person, chi answer): a delegate's, a
        # schedule's or a plugin's /word line is a prompt, its shell line
        # refused (403, nothing queued).
        # A private command (chi.command private: true) is never a message,
        # from anyone, with images or not: refused before the images branch
        # and before CommandIntake.allowed?, nothing written or announced.
        return private_refused(prompt.to_s, "turn") if command_registry.private_command?(prompt.to_s)

        enqueued_id = fetched(parsed, "enqueued_id")
        enqueued_id = SessionInbox.new_enqueued_id unless SessionInbox.valid_enqueued_id?(enqueued_id)
        if images.empty? && @on_command && command_registry.command?(prompt.to_s)
          if CommandIntake.refused?(prompt, client_id) # an agent's ! line too: before allowed? would queue it
            Log.warn(:bridge, "shell_line_refused", client_id: client_id)
            return [{}, 403, { error: CommandIntake::REFUSED_ERROR, detail: CommandIntake::REFUSED }]
          elsif CommandIntake.allowed?(client_id)
            return queue_command_request(sid, prompt.to_s.strip, client_id: client_id, deadline: deadline, author: author,
                                                                     enqueued_id: enqueued_id)
          end
        end
        return CommandIntake.private_args_refused(command_registry.command_name(prompt.to_s)) if command_registry.private_args?(prompt.to_s)

        enqueue_post_turn(sid: sid, prompt: prompt, client_id: client_id, no_interrupt: no_interrupt, author: author,
                          anchors: anchors, images: images, delivery: delivery, deadline: deadline, pending_limit: pending_limit,
                          enqueued_id: enqueued_id)
      end

      def enqueue_post_turn(sid:, prompt:, client_id:, no_interrupt:, author:, anchors:, images:, delivery:, deadline:,
                            pending_limit:, enqueued_id:)
        digest = KnownInput.digest(prompt, images: images, anchors: anchors)
        known = nil
        # Before it is queued: a drain after this may have taken it (#cut_for_steer).
        @post_turn_mutex.synchronize do
          epoch = @steer_cut.input_epoch
          # Whether a queue waits for a running turn: read with the write under
          # the event log, so no :turn_started or :turn_completed falls between.
          # To an idle worker the queued file simply runs as the next turn.
          queued_behind_turn = false
          # Write and announce with the event log held: the worker can't emit
          # this turn's :turn_started (or merge it mid-turn) before
          # :turn_enqueued, and a failed write announces nothing.
          enqueued = @event_log.synchronize do
            raise IntakeClosed if stopped?

            next :known if (known = known_input(enqueued_id))
            next :expired if expired?("turn_expired", deadline, sid: sid, client_id: client_id)
            next :too_many if pending_limit && pending_turns(author) >= pending_limit

            @turn_state.reserve_enqueued_id(enqueued_id)
            # Input goes into a running turn only of its own author: the
            # owner's never into a participant's turn (a steer, a cut), a
            # participant's only into their own; else it queues behind it as
            # a turn of its own, and the ack and :turn_enqueued say so.
            delivery = Delivery::QUEUE unless same_author_steer?(author)
            queued_behind_turn = Delivery.queue?(delivery) && !@accumulator.current_turn.nil?
            unless enqueue_turn(prompt: prompt, client_id: client_id, enqueued_id: enqueued_id,
                                no_interrupt: no_interrupt, images: images, delivery: delivery, author: author, anchors: anchors)
              @turn_state.forget_enqueued_id(enqueued_id)
              next false
            end

            enqueued_event = { type: :turn_enqueued, enqueued_id: enqueued_id, client_id: client_id, prompt: prompt.to_s }
            enqueued_event[:images] = images unless images.empty?
            enqueued_event[:delivery] = Delivery::QUEUE if queued_behind_turn
            enqueued_event[:author] = author if author
            @event_log.announce(enqueued_event)
            @on_input&.call
            true
          end
          return known_reply(enqueued_id, known, digest) if enqueued == :known
          return deadline_passed("turn") if enqueued == :expired
          return [{}, 429, { error: "too_many_turns", detail: ParticipantMessages::TOO_MANY_TURNS }] if enqueued == :too_many
          return [{}, 500, { error: "enqueue_failed", detail: "could not write turn input" }] unless enqueued

          # Queued (outside the event lock): a message sent as +cut+ cuts a
          # running generation that has only been thinking for long, unless a
          # plugin or a client chi doesn't know sent it. An image input never
          # merges mid-turn, so it never cuts. Nothing else cuts: a message
          # that says nothing (an older client, the web composer) goes in at
          # the running turn's next step.
          cut = nil
          cut = @steer_cut.cut_for_steer(Steer.source_for_client(client_id), epoch: epoch) if images.empty? && Delivery.cut?(delivery)
          # A queue to an idle worker is a turn now: the ack says next_step.
          ack_delivery = Delivery.queue?(delivery) && !queued_behind_turn ? Delivery::NEXT_STEP : delivery
          ack = { status: "accepted", enqueued_id: enqueued_id, session_id: @session_id, delivery: ack_delivery }
          ack[:cut] = cut.to_s if cut
          ack[:cut_after] = @engine.steer_cut_after if cut == :waits
          remember_enqueued_request(enqueued_id, digest, ack)
          [{}, 202, ack]
        end
      end

      # What this session has of +id+: this worker's memory, then its files.
      # Read with the event log held, as an input is queued.
      # @return [KnownInput::Known, nil]
      def known_input(id)
        held = @turn_state.enqueued_state(id)
        known = KnownInput.find(session_dir, id, session: @engine.session, live: true, held: held)
        first = @enqueued_requests[id]
        known && first ? known.with(digest: first[:digest]) : known
      end

      def known_reply(id, known, digest)
        return [{}, 409, KnownInput::CONFLICT] if known.other?(digest)

        ack = @enqueued_requests.dig(id, :ack) || { status: "accepted", enqueued_id: id, session_id: @session_id }
        [{}, 202, ack.merge(known.to_wire)]
      end

      def remember_enqueued_request(id, digest, ack)
        @enqueued_requests[id] = { digest: digest, ack: ack }
        @enqueued_request_order.delete(id)
        @enqueued_request_order << id
        @enqueued_requests.delete(@enqueued_request_order.shift) while @enqueued_requests.size > TurnState::ENQUEUED_ID_HISTORY
      end

      # POST /session/:id/turn/dequeue {enqueued_id, client_id?, deadline?}:
      # take back a queued message (one that waits for the running turn's
      # end: a queue or an image message) before a turn takes it. With the
      # event log held, as its enqueue was, so :turn_dequeued always follows
      # its :turn_enqueued; the file is claimed as the drain claims it (one
      # rename wins), deleted, and its tombstone left for a wait on its turn
      # (SessionInbox.take_queued_input). It never wakes the worker.
      # 200 {status: "removed", enqueued_id, prompt}; 409 already_started (a
      # turn took it, or the snapshot still lists it with no file left: taken,
      # not announced yet), 409 not_queued (a next-step message: a drain may
      # merge it any moment); 404 unknown_enqueued_id (never not_found: that is
      # the unrouted path's, what a worker older than the route answers);
      # 408 past its +deadline+ (see #handle_post_turn), nothing removed.
      def handle_dequeue_turn(session_id, body)
        parsed = parse_json(body)
        return [{ "Allow" => "POST" }, 400, { error: "invalid_json" }] unless parsed.is_a?(Hash)

        id = fetched(parsed, "enqueued_id").to_s.strip
        return [{ "Allow" => "POST" }, 400, { error: "missing_fields", detail: "enqueued_id required" }] if id.empty?

        deadline = fetched(parsed, "deadline")
        return BAD_DEADLINE unless deadline_valid?(deadline)

        client_id = fetched(parsed, "client_id")
        taken, input = @event_log.synchronize do
          raise IntakeClosed if stopped?
          next [:expired, nil] if expired?("dequeue_expired", deadline, sid: session_id, enqueued_id: id)

          SessionInbox.take_queued_input(session_dir, id).tap do |status, _|
            if status == :removed
              @turn_state.drop_enqueued_id(id)
              @event_log.announce(type: :turn_dequeued, enqueued_id: id, client_id: client_id)
            end
          end
        end
        dequeue_reply(taken, id, input)
      end

      # Whether input from +author+ may go into the running turn: the owner's
      # into the owner's (or none running), a participant's into their own
      # only (none running: theirs runs as the next turn, a queue). Read with
      # the event log held.
      def same_author_steer?(author)
        sender = Speaker.sender_author(author)
        running = @accumulator.participant_author
        return running.nil? if sender.nil?
        return false if @accumulator.current_turn.nil?

        running == sender
      end

      # +author+'s turns running or waiting: the running turn when it is
      # theirs, and their queued ones. Read with the event log held.
      def pending_turns(author)
        running = TurnOrigin.of(@accumulator.current_turn&.dig(:origin)).participant_author == author ? 1 : 0
        running + @accumulator.queued.count { |row| row[:author] == author }
      end

      # 403 not_permitted for a participant's +what+ (a command, a shell
      # line), with its audit line.
      def participant_refused(sid, author, what)
        Participants.log(sid, :refused, state_dir: File.dirname(session_dir), participant: Speaker.participant_id(author), what: what,
                                        reason: "not_permitted")
        [{}, 403, { error: "not_permitted", detail: Participants::NOT_PERMITTED }]
      end

      def dequeue_reply(taken, id, input)
        case taken
        when :removed then [{}, 200, { status: "removed", enqueued_id: id, prompt: input.prompt.to_s, session_id: @session_id }]
        when :expired then deadline_passed("removal")
        when :not_queued
          [{}, 409, { error: "not_queued", detail: "only a message queued for after the turn can be removed", enqueued_id: id }]
        when :claimed then [{}, 409, { error: "already_started", enqueued_id: id }]
        else
          return [{}, 409, { error: "already_started", enqueued_id: id }] if @accumulator.queued.any? { |q| q[:enqueued_id] == id }

          [{}, 404, { error: "unknown_enqueued_id", enqueued_id: id }]
        end
      end

      # Write a turn into this session's input dir, reusing the file IPC the
      # worker polls. Never calls run_turn across the boundary. Hold: worker-side.
      def enqueue_turn(prompt:, client_id: nil, enqueued_id: nil, no_interrupt: false, images: [], delivery: nil, author: nil,
                       anchors: nil)
        SessionInbox.write_input(session_dir, prompt: prompt, client_id: client_id, enqueued_id: enqueued_id,
                                              no_interrupt: no_interrupt, images: images, delivery: delivery, author: author,
                                              anchors: anchors)
      end
    end
  end
end
