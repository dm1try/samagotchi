# frozen_string_literal: true

require_relative "../turn_anchors"
require_relative "../archive_store"
require_relative "../client_id"
require_relative "../degrade"
require_relative "../known_input"
require_relative "../delivery"
require_relative "../log"
require_relative "../session"
require_relative "../session_chain/links"
require_relative "../session_chain/successor"
require_relative "../session_inbox"
require_relative "../session_transition"
require_relative "../speaker"
require_relative "../turn_flow"
require_relative "../worker_link"
require_relative "../worker_presence"
require_relative "arrival"

module Samagotchi
  class SessionManager
    # How long a turn waits for the Bridge of a worker a resume just spawned.
    TURN_BRIDGE_WAIT = 5.0
    # How long a held participant delivery waits for its worker before refusing.
    HOLDER_WAIT = 4.0

    # What #deliver_turn did with a message.
    # +status+ :accepted; :refused (the Bridge refused it, or a queue would
    # reach a worker that doesn't queue); :timeout (no worker took it in
    # time, or none confirmed it: #arrival_unknown?); :failed (the input
    # file couldn't be written).
    # +via+ :bridge (the worker's Bridge answered) or :file (the input-file
    # fallback); nil when nothing went in.
    # +ack+ the Bridge's reply body, or the file's {"status", "enqueued_id",
    # "session_id"}: string keys either way, {} for none.
    # +code+ a refusal's HTTP status.
    DeliverResult = Data.define(:status, :via, :ack, :code) do
      def initialize(status:, via: nil, ack: {}, code: nil) = super(status:, via:, ack: ack || {}, code:)

      # A turn posted to a remote's chi web without its answer. No id of the
      # sender's goes with it: sending it again may run it twice.
      # @param remote [String] the remote's name
      # @param why [String] the transport's words, or the odd answer's status
      # @return [DeliverResult] :timeout, #arrival_unknown?
      def self.lost(remote, why)
        words = Arrival.unknown_words(who: "chi web on #{remote}")
        new(status: :timeout, ack: Arrival.unknown_ack("#{words} (#{why})"))
      end

      def accepted? = status == :accepted

      # Sent as an input file (no Bridge): its turn and outcome carry the
      # file's enqueued_id, which a wait follows (chi send --wait).
      def file? = via == :file

      # @return [String, nil] the id the message's turn will carry
      def enqueued_id
        id = ack["enqueued_id"].to_s
        id.empty? ? nil : id
      end

      # Whether the worker took the line as a session command (a POST /turn
      # answered with its command_id).
      def command? = !ack["command_id"].to_s.empty?

      def error = ack["error"]

      def detail = ack["detail"]

      # How a delivery that did not go in reads, as one line: the word for it
      # (refused: a worker older than queueing or without a requested feature,
      # or a remote refused it as chi send refuses it here; failed: it simply
      # did not get in) and its reason. chi send prints it, and the delegate
      # tool's follow-up says it after "Error: session <id8>".
      # @return [String]
      def refusal_text
        refused = error == Delivery::QUEUE_UNAVAILABLE["error"] ||
                  error == Delivery::ASK_UNAVAILABLE["error"] ||
                  error == Delivery::FORWARD_UNAVAILABLE["error"] ||
                  error == Delivery::PAIR_UNAVAILABLE["error"] ||
                  continued? || busy? || wake_refused? || deleting? || DeliverResult::REMOTE_REFUSALS.include?(error)
        "#{refused ? "refused" : "failed"}: #{detail || "could not queue it"}"
      end

      # Whether the message may have arrived all the same (Arrival): #detail
      # says so, and what is safe to do. A :timeout without it did not go in.
      def arrival_unknown? = ack["arrival"] == Arrival::UNKNOWN

      # Not sent, only because no worker there was sure to read a vouched
      # anchor of it (TurnAnchors::Rule): one older than the anchor, or none
      # up yet to say. The same message without the anchor may go.
      def unvouched? = ack["unvouched"] == true || error == ReplyFor::UNAVAILABLE["error"]

      # What the worker applied (a Bridge ack only): the delivery asked for,
      # or next_step for a --queue that found no turn running; nil from the
      # input file or a worker older than delivery.
      def delivery = ack["delivery"]

      # A followed send refused: a continue took the archived link it named
      # (deliver_turn's follow:); the sender resolves the head again.
      def continued? = error == DeliverResult::CONTINUED

      # A transition (another change than a continue naming its new link)
      # held the session's transition lock (DeliverResult::BUSY): nothing
      # went in; the sender tries again in a moment.
      def busy? = error == DeliverResult::BUSY

      # A stopped or archived session its sender may not wake
      # (DeliverResult::STOPPED / ARCHIVED: only a person's message does).
      def wake_refused? = DeliverResult::WAKE_REFUSALS.include?(error)

      # The id was taken before (KnownInput): nothing went in now. ack's state
      # says what became of it.
      def known? = ack["known"] == true

      # A stopped session's refusal (DeliverResult::STOPPED): only ever a
      # non-owner's, since the owner's message un-stops it. chi send adds
      # how its user starts it again (ChiInvocation#start_stopped).
      def stopped? = error == DeliverResult::STOPPED["error"]

      # A session being deleted (DeliverResult::DELETING): nothing went in.
      def deleting? = error == DeliverResult::DELETING["error"]

      # A --cut's outcome ("now", "waits", "off"), nil when nothing was cut.
      def cut = ack["cut"]

      # The steer cut-after seconds, with a cut that waits only.
      def cut_after = ack["cut_after"]
    end

    # A remote's refusals of what this machine checks before sending (a
    # parent's /more yes, a loosening /parent-answers, images to a
    # model that can't see them): its turn route's error codes. Named on
    # DeliverResult, not inside its Data.define block, where a constant
    # would land on SessionManager.
    DeliverResult::REMOTE_REFUSALS = %w[parent_answers_refused parent_continue_refused no_vision].freeze
    # A followed send's refusal (DeliverResult#continued?), here and from a
    # remote's turn route alike.
    DeliverResult::CONTINUED = "link_continued"
    # Any sender's turn while a transition holds the session's transition
    # lock and names no continue's new link (DeliverResult#busy?): 409,
    # nothing written, its detail SessionTransition::Busy's words. The code
    # a continue's own busy refusal has on the wire too (SessionContinue::
    # Refused :transition_busy).
    DeliverResult::BUSY = "transition_busy"
    # An unattended sender's turn (a schedule, a plugin, a delegate
    # follow-up, a participant: ClientId.wake_kind) to a session its owner
    # stopped or archived: refused, nothing written (a 409 from chi web).
    # The one wording of each; a caller adds who and which session.
    DeliverResult::STOPPED = { "error" => "session_stopped",
                               "detail" => "the session is stopped; only its owner's message starts it again" }.freeze
    DeliverResult::ARCHIVED = { "error" => "session_archived",
                                "detail" => "the session is archived; only its owner's message brings it back" }.freeze
    DeliverResult::WAKE_REFUSALS = [DeliverResult::STOPPED["error"], DeliverResult::ARCHIVED["error"]].freeze
    # Any sender's turn to a session a deleter holds (its owner lock kind
    # deleting: a delete, an empty session's discard), or that went while
    # the input was written: refused (a 409 from chi web), its file taken
    # back (SessionInbox.withdraw), never accepted and then removed.
    DeliverResult::DELETING = { "error" => "session_deleting", "detail" => "the session is being deleted" }.freeze

    # The lock of an input file written only after a look at the others: a
    # participant's (their limit), one with the sender's own id (KnownInput).
    INPUT_FILE_LOCK = "participants.lock"

    # Delivery: a user message into a session, the way a UI sends one (its
    # Bridge, else the input file). Calls SpawnPart's resume_session and the
    # facade's session_owner through +manager+ (this class by default).
    # Meant to be loaded through samagotchi/session_manager.
    module DeliveryPart
      # Write a user turn into a session's input directory via the same file IPC
      # the worker polls. Reused by the bridge's POST surface so a turn is
      # fire-and-forget and never calls run_turn across the thread/process
      # boundary. The file is JSON carrying the sender's ids.
      # @param client_id [String] the sender (ClientId), always named
      # @param enqueued_id [String, nil] the id its ACK / :turn_enqueued carry
      # @param delivery [String, nil] the wire value: "next_step" (default),
      #   "cut" or "queue"
      # @param images [Array<Hash>] image refs ({file:, name:}) in the
      #   session's images/
      # @return [String, false] the input file's path, or false.
      def write_turn_input(session_id, prompt:, client_id:, enqueued_id: nil, no_interrupt: false, state_dir: nil,
                           images: [], delivery: nil, author: nil, anchors: nil)
        session_dir = Session.session_dir(session_id, state_dir: state_dir || Session.default_state_dir)
        SessionInbox.write_input(session_dir, prompt: prompt, client_id: client_id, enqueued_id: enqueued_id,
                                              no_interrupt: no_interrupt, images: images, delivery: delivery, author: author,
                                              anchors: anchors)
      end

      # Hand a user message to the session the way a UI does, for the web
      # composer and `chi send` alike: wakes the worker when none runs, posts
      # through its Bridge so every live UI sees :turn_enqueued, and falls back
      # to the input file when the Bridge is gone (a worker closing it on idle
      # exit). Race-safe against a TUI taking the session, or the worker
      # exiting, between the resume and the write.
      # @param client_id [String] the sender (ClientId), always named: its
      #   kind picks the wake row (ClientId.wake_kind): a person's (chi send,
      #   a web tab, a TUI) un-stops a stopped session and starts an archived
      #   link; a schedule's, a plugin's, a delegate's, a participant's or an
      #   unknown one's is refused there (:refused 409, DeliverResult::STOPPED
      #   / ARCHIVED, nothing written); anyone's to a session being deleted
      #   is refused (:refused 409, DeliverResult::DELETING)
      # @param images [Array<Hash>] refs ({file:, name:}) already in images/
      # @param delivery [String, nil] what the message asks the running turn
      #   for: "next_step" (default), "cut" or "queue"
      # @param no_interrupt [Boolean] the turn runs with the raised iteration
      #   limit (an attached TUI's --no-interrupt), through the Bridge or the
      #   file; sent only when true, so older callees see no new field
      # @param author [String, nil] who wrote it when it isn't the session's
      #   owner (Web::Principal#author: chi web stamps it, never the body);
      #   to the Bridge or the file only when given, so an owner's turn is
      #   sent and saved as before
      # @param pending_limit [Integer, nil] with +author+: how many of their
      #   turns may be running or waiting (the Bridge counts them; with no
      #   worker, their waiting files): :refused 429 too_many_turns past it
      # @param anchors [TurnAnchors, Hash, nil] a Verify turn's claim, a Revise
      #   turn's draft: each refused (409, its UNAVAILABLE) by a worker without
      #   its feature
      # @param follow [Boolean] the sender resolved +session_id+ as its
      #   chain's head (chi send: SessionAccess#head), so an archived link a
      #   continue took since is refused (:refused 409 link_continued, nothing
      #   written: #follow_guard) rather than un-archived beside its new link;
      #   the sender resolves again. Others name the id they mean (the web
      #   composer, schedules, delegates, plugins, participants). Any
      #   sender's turn is delivered under the session's transition lock
      #   shared (its row's hold, InboxDelivery::Hold): while a transition
      #   holds it, :refused 409 link_continued naming a continue's new link
      #   (successor_id), else 409 transition_busy (DeliverResult::BUSY).
      # @param manager [#resume_session, #write_turn_input] this class, or a
      #   stand-in (the web's specs); #session_owner is optional
      # @param bridge [#call, nil] returns the BridgeClient or nil; defaults to
      #   the session's sidecar, waiting TURN_BRIDGE_WAIT for a new worker's
      # @param enqueued_id [String, nil] the turn's id, the caller's (an ask's
      #   request_id: SessionInbox.enqueued_id_for), so a retry with the same
      #   one is the Bridge's duplicate and the file's one claim; nil mints one.
      #   One the session had before (#known_delivery) sends nothing: :accepted,
      #   #known?, or :refused 409 enqueued_id_conflict for another text's
      # @param resend [Boolean] a page sends it again by itself, no person did
      #   now: it neither un-stops nor un-archives (the :automatic row)
      # @return [DeliverResult] :accepted (via the Bridge or a file),
      #   :refused when the Bridge refused the request (any 4xx with an
      #   error: bad images, a delivery it doesn't run) or a queue would reach
      #   a worker that doesn't queue (no file then: it would steer), :timeout
      #   when no worker took it in time or none confirmed it (no file then;
      #   DeliverResult#arrival_unknown? tells them apart), or
      #   :failed when the input file couldn't be written
      # @raise [OwnedByTUI] a one-turn chi run owns the session
      # @raise [ArgumentError] no such session, or no client_id
      def deliver_turn(session_id, prompt:, client_id:, images: [], delivery: nil, no_interrupt: false,
                       author: nil, pending_limit: nil, anchors: nil, follow: false, state_dir: nil, manager: self,
                       bridge: nil, enqueued_id: nil, resend: false)
        raise ArgumentError, "deliver_turn needs the sender's client_id" if client_id.to_s.empty?

        # A minted id is new: nothing to look up.
        digest = KnownInput.digest(prompt, images: images, anchors: anchors) if enqueued_id
        enqueued_id ||= SessionInbox.new_enqueued_id
        policy = send_policy(client_id, resend: resend)
        try_delivery = lambda do
          deliver_turn_now(session_id, prompt: prompt, client_id: client_id, images: images, delivery: delivery,
                                       no_interrupt: no_interrupt, author: author, pending_limit: pending_limit,
                                       anchors: anchors, state_dir: state_dir, manager: manager, bridge: bridge,
                                       enqueued_id: enqueued_id, digest: digest, policy: policy, resend: resend)
        end
        follow_guard(session_id, state_dir, follow, policy) do
          result = try_delivery.call
          next result unless result == :held

          outcome = await_holder(session_id, state_dir)
          if retry_held_delivery?(outcome)
            result = try_delivery.call
            next result unless result == :held
          end
          worker_held_refusal(session_id, outcome, policy)
        end
      end

      # The answer for an input the session has already (KnownInput.find), read
      # before anything is woken or written; nil: send it. One that still waits
      # as a file with no worker wakes one, as its first delivery did. While a
      # worker runs the session its Bridge answers (it knows what is only in
      # memory), but for the look right before a file is written (+last+).
      # A page's own +resend+ of one that waits in a stopped or an archived
      # session wakes nothing, and isn't refused either (the page would take the
      # line back, and an edited one would run beside it): waits_in says where.
      # @return [DeliverResult, nil]
      def known_delivery(session_id, enqueued_id:, digest:, policy:, state_dir: nil, manager: self, last: false, resend: false)
        dir = Session.session_dir(session_id, state_dir: state_dir || Session.default_state_dir)
        presence = delivery_presence(manager, session_id, state_dir)
        live = presence.owned?
        return nil if live && !last

        known = KnownInput.find(dir, enqueued_id, session: marks_of(session_id, state_dir), live: live) or return nil
        return DeliverResult.new(status: :refused, code: 409, ack: KnownInput::CONFLICT) if known.other?(digest)

        waits_in = (presence.stop_marked? && "stopped") || (presence.archived? && "archived") || nil if resend && known.queued?
        refused = start_for_send(manager, session_id, state_dir, policy, before: true) if known.queued? && !live && !waits_in
        refused || DeliverResult.new(status: :accepted, via: :file,
                                     ack: { "status" => "accepted", "enqueued_id" => enqueued_id,
                                            "session_id" => session_id, **known.to_wire, "waits_in" => waits_in }.compact)
      end

      # The wake row of a sender's turn or command: its own, or for a page's
      # own resend the one that never undoes a stop or an archive.
      def send_policy(client_id, resend: false)
        resend ? InboxDelivery::WakePolicy.for(:automatic) : InboxDelivery::WakePolicy.for_sender(client_id)
      end

      # The session's last turn and running mark, without its messages.
      private def marks_of(session_id, state_dir)
        Session.load(session_id, state_dir: state_dir || Session.default_state_dir, messages: false)
      rescue ArgumentError, SystemCallError
        nil
      end

      # Wait once for a worker that held a participant's delivery back. A
      # migrating holder is waited for; a deleter is not a worker starting.
      private def await_holder(session_id, state_dir)
        dir = Session.session_dir(session_id, state_dir: state_dir || Session.default_state_dir)
        give_up = lambda do |outcome|
          outcome.is_a?(WorkerLink::None) || outcome.is_a?(WorkerLink::Stale) ||
            outcome.is_a?(WorkerLink::Skew) ||
            (outcome.is_a?(WorkerLink::Starting) && (outcome.stuck || outcome.owner&.deleting?))
        end
        WorkerLink.await(session_id, session_dir: dir, timeout: HOLDER_WAIT, unlink: false, give_up: give_up)
      end

      # The second try is safe only when its own first check can decide the
      # delivery: a Live worker, no worker, a one-turn run, or a deleter.
      private def retry_held_delivery?(outcome)
        outcome.live? || outcome.is_a?(WorkerLink::None) || outcome.is_a?(WorkerLink::Stale) ||
          (outcome.is_a?(WorkerLink::Starting) && outcome.owner&.deleting?)
      end

      # The delivery under the sender's row's transition hold
      # (InboxDelivery::Hold.under: SessionTransition.shared, never waited
      # for), across all of it: the resume, the Bridge's wait and post, the
      # file and the second liveness check (a frozen worker's post, up to
      # BridgeClient::READ_TIMEOUT, keeps a continue of the session waiting
      # that long, and refused busy past its LOCK_WAIT), so no transition
      # starts between the check and the input going in. Refused, nothing
      # written, while one holds it: link_continued naming the continue's
      # new link, else transition_busy. Inside it, a followed send (follow:)
      # to an archived link a continue took (a successor saved) is refused
      # too: chi send resolves again (SendCommand#target). Head.resolve
      # answers the sender before the delivery: a continue that ends or
      # starts in between is caught here.
      # @return [DeliverResult] the block's, or the refusal
      private def follow_guard(session_id, state_dir, follow, policy)
        sd = state_dir || Session.default_state_dir
        held = ->(successor, busy) { held_refusal(session_id, successor, busy, policy) }
        InboxDelivery::Hold.under(policy, session_id, sd, refused: held) do
          if follow && Session.valid_id?(session_id) && ArchiveStore.archived?(Session.session_dir(session_id, state_dir: sd)) &&
             (successor = SessionChain::Successor.of(session_id, state_dir: sd, anchor: false))
            next continued_refusal(session_id, successor)
          end

          yield
        end
      end

      # A turn a transition's hold refused: the continue's new link named
      # (link_continued), else busy (transition_busy, the Busy the hold
      # already read: Hold.under, the one Busy.held a refusal makes).
      private def held_refusal(session_id, successor, busy, policy)
        Log.info(:worker, "send_transition_refused", sid: session_id[0, 8], kind: policy.kind,
                                                     successor: successor&.id.to_s[0, 8])
        return continued_refusal(session_id, successor) if successor

        DeliverResult.new(status: :refused, code: 409,
                          ack: { "error" => DeliverResult::BUSY, "detail" => busy.message,
                                 "session_id" => session_id })
      end

      private def continued_refusal(session_id, successor)
        DeliverResult.new(status: :refused, code: 409,
                          ack: { "error" => DeliverResult::CONTINUED,
                                 "detail" => "#{SessionChain::Continued.for(session_id, successor).message}; send again in a moment",
                                 "session_id" => session_id, "successor_id" => successor.id })
      end

      private def deliver_turn_now(session_id, prompt:, client_id:, images:, delivery:, no_interrupt:, author:,
                                   pending_limit:, anchors:, state_dir:, manager:, bridge:, enqueued_id:, digest:, policy:,
                                   resend:)
        anchors = TurnAnchors.from(anchors)
        session_dir = Session.session_dir(session_id, state_dir: state_dir || Session.default_state_dir)
        bridge ||= lambda do
          link = WorkerLink.await(session_id, session_dir: session_dir, timeout: TURN_BRIDGE_WAIT)
          link.live? ? link.client(session_id) : nil
        end
        look = { enqueued_id: enqueued_id, digest: digest, policy: policy, state_dir: state_dir, manager: manager, resend: resend }
        known = known_delivery(session_id, **look) if digest
        return known if known

        # Its refusals (no session, a one-turn run's, a scratch one) are
        # resume_session's to raise, in their one wording.
        refused = start_for_send(manager, session_id, state_dir, policy, before: true)
        return refused if refused

        never_reached = true
        reply = nil
        # Another session's question gets a new id once its turn has ended
        # (Tools::AskSession#request_id), so it isn't told that it is safe.
        same_id = !digest.nil? && !from_session?(client_id)
        if (client = bridge.call)
          never_reached = false
          if (missing = anchors.present.find { |anchor| !worker_has?(client, anchor.class::FEATURE) })
            return DeliverResult.new(status: :refused, code: 409, ack: missing.class::UNAVAILABLE)
          end
          # A worker from before queueing (no "delivery" feature) ignores the
          # field or refuses it; either way a file would steer the running turn.
          return queue_unavailable if Delivery.queue?(delivery) && !worker_has?(client, Delivery::QUEUE_FEATURE)
          # A participant's turn only to a worker that runs it under the
          # owner's rules: an older one would run it read-only.
          return pair_unavailable if Speaker.participant_author?(author) && !worker_has?(client, Delivery::PAIR_FEATURE)
          # Another session's question only to a worker that runs it as a visitor's.
          return ask_unavailable if ClientId.session?(client_id) && !worker_has?(client, Delivery::ASK_FEATURE)
          # The owner's words from another session only to one that shows who passed them on.
          return forward_unavailable if ClientId.forward?(client_id) && !worker_has?(client, Delivery::FORWARD_FEATURE)
          # A participant's Revise only to a worker that checks it at the
          # stamp (ParticipantRevise): an older one would stamp it unchecked.
          if Speaker.participant_author?(author) && anchors.revises && !worker_has?(client, ReviseAnchor::PARTICIPANT_FEATURE)
            return DeliverResult.new(status: :refused, code: 409, ack: ReviseAnchor::PARTICIPANT_UNAVAILABLE)
          end

          begin
            options = { prompt: TurnFlow.line_for(prompt) { client.features }, client_id: client_id, enqueued_id: enqueued_id }
            options[:images] = images unless images.empty?
            # An old worker ignores the field: it cuts anyway (its own default).
            options[:delivery] = delivery unless Delivery.next_step?(delivery)
            options[:no_interrupt] = true if no_interrupt
            options[:author] = author if author
            options[:pending_limit] = pending_limit if author && pending_limit
            options[:anchors] = anchors unless anchors.empty?
            reply = client.post_turn(**options)
            ack = reply.json
            return DeliverResult.new(status: :accepted, via: :bridge, ack: ack) if reply.status == 202 && ack.is_a?(Hash)
            # Read after its deadline and dropped: a file would run it after all.
            return timed_out(Arrival::NOT_SENT) if ack.is_a?(Hash) && ack["error"] == "deadline_passed"
            # Any other 4xx with an error is a refusal (bad images, a delivery
            # it doesn't run, a client bug): a file would bypass it, and a
            # refused queue would steer. A 413 (a body over the Bridge's
            # limit, a big piped chi send) and a 5xx keep the file fallback
            # below, which carries the delivery (a queue too).
            if (400..499).cover?(reply.status) && reply.status != 413 && ack.is_a?(Hash) && ack["error"]
              return DeliverResult.new(status: :refused, via: :bridge, code: reply.status, ack: ack)
            end
          rescue Errno::ECONNREFUSED
            never_reached = true
            nil # no worker read the turn: a held delivery can retry it
          rescue Errno::ETIMEDOUT
            # No reply in time: the worker may have the turn (it read it and
            # answered too late), or drops it when it reads it past the
            # request's deadline (BridgeClient#post_turn). A file could run it
            # after all, so none is written, and neither is claimed.
            return arrival_unknown(same_id)
          rescue SystemCallError, IOError
            nil # an uncertain post: only the owner's file fallback is safe
          end
        end
        # A participant's file only for a worker started after it: a worker
        # still holding the session with its Bridge gone may be an older one,
        # which would run it without the pair boundary. A post that may have
        # reached the Bridge is not retried or written as a file while a worker
        # still holds the lock; once nobody does, the file is written as before.
        # (A one-turn chi run holding it is refused as for anyone, below.)
        # So is another session's question or forward (an older worker runs it
        # with no header).
        if (Speaker.participant_author?(author) || from_session?(client_id)) &&
           (holder = delivery_presence(manager, session_id, state_dir)).owned? && !holder.tui_owned?
          return :held if never_reached

          return unconfirmed_post(reply, same_id)
        end

        # A vouched anchor's file (an ask's reply_for: TurnAnchors::Rule) only
        # for a worker whose sidecar lists its feature, when no Bridge
        # answered: a worker that starts for the file may be an older chi
        # (a session restarts on the chi home that made it), which would
        # drop the anchor and run the turn without it. One that doesn't
        # list it is refused as the Bridge refuses (its UNAVAILABLE); no
        # sidecar to read (a worker starting, leaving, or none) is a retry,
        # and so is a sidecar no worker holds (a dead worker's leftover:
        # whatever starts next may be older), as the agent rule's owned?.
        refused = unvouched_refused(anchors, session_dir, -> { delivery_presence(manager, session_id, state_dir).owned? }) unless client
        return refused if refused

        input = { prompt: prompt, client_id: client_id, enqueued_id: enqueued_id, state_dir: state_dir }
        input[:images] = images unless images.empty?
        input[:delivery] = delivery unless Delivery.next_step?(delivery)
        input[:no_interrupt] = true if no_interrupt
        input[:author] = author if author
        input[:anchors] = anchors unless anchors.empty?
        path = input_file_lock(session_dir, digest || (author && pending_limit)) do
          # The same line, sent again while this one waited for the worker: one
          # of the two writes the file.
          known = known_delivery(session_id, **look, last: true) if digest
          next known if known

          # No worker: the participant's waiting files are all their turns,
          # counted and written under one lock (the Bridge counts under its).
          next :too_many if author && pending_limit && pending_files(session_dir, author) >= pending_limit

          manager.write_turn_input(session_id, **input)
        end
        if path == :too_many
          return DeliverResult.new(status: :refused, code: 429,
                                   ack: { "error" => "too_many_turns", "detail" => ParticipantMessages::TOO_MANY_TURNS })
        end
        return path if path.is_a?(DeliverResult)
        return DeliverResult.new(status: :failed) unless path

        # A TUI that took the session between the resume and the write never
        # reads input files; a later worker would replay this one.
        # A worker that idle-exited since the resume never reads it either:
        # wake a new one. (The exiting worker also looks for input it left;
        # one the first resume spawned that is still starting is left be.)
        refused = start_for_send(manager, session_id, state_dir, policy, before: false, written: path) do
          FileUtils.rm_f(path) if path.is_a?(String)
          raise OwnedByTUI, session_id
        end
        # A delete that took the lock between the check and the write: the
        # file is taken back (unless a worker claimed it already).
        return refused if refused && SessionInbox.withdraw(path, session_id, state_dir: state_dir || Session.default_state_dir)

        DeliverResult.new(status: :accepted, via: :file,
                          ack: { "status" => "accepted", "enqueued_id" => enqueued_id, "session_id" => session_id })
      end

      # deliver_turn's two liveness checks, on the sender's row of the session
      # inbox (+policy+, #send_policy: a person's send un-stops
      # and starts an archived link; an unattended sender's does neither,
      # and +before+ the write it gets DeliverResult::STOPPED / ARCHIVED,
      # nothing written; after it, a stop or archive that landed since wins
      # and the input waits for the next start). The row follows a chain,
      # deliver_turn doesn't: it acts on
      # the id it is given, and a caller that follows (chi send) resolves
      # the head first (SessionAccess#head): resume_session unless a
      # worker holds the session or one is being started. Its refusals (no
      # session, a one-turn run's, a scratch one) are resume_session's to
      # raise, in their one wording: +before+ the write, a session it would
      # not resume is checked for them (WakePolicy#refusal: the file read
      # only then, resume_session reads it otherwise); after it, a one-turn
      # run that took the session since runs the block, and a worker that
      # is leaving (OwnerLock::Owner#leaving?: its Bridge closed, the lock
      # held for its last work) has its input served by its own respawn
      # (WorkerBoot's leave): a stop that landed before this send is
      # cleared, as resume_session clears it (a person's send un-stops); one
      # that lands after it still wins. A deleter holding the lock refuses
      # any sender, before the write and after it (DeliverResult::DELETING),
      # and so does a session gone after the write (+written+, the file's
      # path: a stand-in manager's write makes none).
      # @return [DeliverResult, nil] the refusal of a wake the sender may not
      #   make (+before+ only) or of a session being deleted, else nil
      private def start_for_send(manager, session_id, state_dir, policy, before:, written: nil)
        presence = delivery_presence(manager, session_id, state_dir)
        outcome = policy.decide(presence)
        yield if outcome == :owned && block_given?
        if outcome == :deleting || (outcome == :gone && !before)
          if before || written.is_a?(String)
            Log.info(:worker, "send_deleting_refused", sid: session_id[0, 8], kind: policy.kind, before: before)
            return DeliverResult.new(status: :refused, code: 409, ack: DeliverResult::DELETING)
          end
          return nil if outcome == :deleting
        end
        if %i[stopped archived].include?(outcome)
          return nil unless before

          refusal = outcome == :stopped ? DeliverResult::STOPPED : DeliverResult::ARCHIVED
          Log.info(:worker, "send_wake_refused", sid: session_id[0, 8], kind: policy.kind, outcome: outcome)
          return DeliverResult.new(status: :refused, code: 409, ack: refusal)
        end
        if !before && outcome == :live && policy.unstops && presence.stop_marked? && presence.owner&.leaving?
          Session.clear_stopped(session_id, state_dir: state_dir || Session.default_state_dir)
          Log.info(:worker, "send_unstopped_leaving", sid: session_id[0, 8])
        end
        if %i[live starting].include?(outcome)
          return nil unless before

          load = -> { Session.load(session_id, state_dir: state_dir || Session.default_state_dir) }
          return nil unless policy.refusal(presence, load: load)
        end
        manager.resume_session(session_id, state_dir: state_dir)
        nil
      end

      # Whether the worker +client+ talks to names +feature+: the features of
      # the sidecar the client was made from (the Live link WorkerLink.await
      # found), not a second read of bridge.json.
      private def worker_has?(client, feature) = client.features.include?(feature)

      # The block under the session's input file lock (a file lock:
      # chi web's threads, and another chi web), when +locked+; else as is.
      private def input_file_lock(session_dir, locked)
        return yield unless locked

        FileUtils.mkdir_p(session_dir)
        File.open(File.join(session_dir, INPUT_FILE_LOCK), File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          yield
        end
      end

      private def pending_files(session_dir, author)
        SessionInbox.find_new_input_files(session_dir).count do |file|
          data = JSON.parse(File.read(file))
          data.is_a?(Hash) && data["author"] == author
        rescue JSON::ParserError, SystemCallError
          false
        end
      end

      private def queue_unavailable
        DeliverResult.new(status: :refused, code: 409, ack: Delivery::QUEUE_UNAVAILABLE)
      end

      # A participant's turn or another session's question held back while
      # an exiting worker holds the session.
      private def exiting_refused
        DeliverResult.new(status: :timeout, via: :file,
                          ack: { "error" => "worker_timeout",
                                 "detail" => "the session's worker is exiting, #{Arrival::NOT_THIS_TIME}; send it again" })
      end

      # The final refusal after the one bounded holder wait and, when safe,
      # one complete second delivery try.
      private def worker_held_refusal(session_id, outcome, policy)
        state = if outcome.is_a?(WorkerLink::Leaving)
                  "leaving"
                elsif outcome.is_a?(WorkerLink::Starting)
                  "starting"
                else
                  "other"
                end
        Log.info(:worker, "send_held_refused", sid: session_id[0, 8], kind: policy.kind, state: state)
        return exiting_refused if outcome.is_a?(WorkerLink::Leaving)
        return starting_refused if outcome.is_a?(WorkerLink::Starting)

        timed_out("the session's worker did not answer, #{Arrival::NOT_THIS_TIME}")
      end

      private def starting_refused
        DeliverResult.new(status: :timeout, via: :file,
                          ack: { "error" => "worker_timeout",
                                 "detail" => "the session's worker is still starting, #{Arrival::NOT_THIS_TIME}; " \
                                             "send it again in a moment" })
      end

      # Whether the worker whose sidecar is in +session_dir+ names
      # +feature+ (a vouched anchor's): true, false, or nil when there is no sidecar to read (a
      # worker leaving, starting, or gone).
      private def sidecar_names(session_dir, feature)
        link = WorkerLink.resolve(session_dir, unlink: false)
        sidecar = link.respond_to?(:sidecar) ? link.sidecar : nil
        sidecar ? Array(sidecar.features).include?(feature) : nil
      end

      # The refusal of a file for +anchors+' vouched members (#deliver_turn_now):
      # nil when there are none or the sidecar of a worker holding the
      # session (+owned+, read only when needed) lists each one's feature.
      private def unvouched_refused(anchors, session_dir, owned)
        vouched = anchors.vouched
        return nil if vouched.empty?

        names = owned.call ? ->(feature) { sidecar_names(session_dir, feature) } : ->(_feature) {}
        missing = vouched.find { |anchor| names.call(anchor.class::FEATURE) != true }
        return nil unless missing
        return DeliverResult.new(status: :refused, code: 409, ack: missing.class::UNAVAILABLE) if names.call(missing.class::FEATURE) == false

        DeliverResult.new(status: :timeout, via: :file,
                          ack: { "error" => "worker_timeout",
                                 "detail" => "the session's worker isn't up yet, #{Arrival::NOT_THIS_TIME}; send it again",
                                 "unvouched" => true })
      end

      private def ask_unavailable = DeliverResult.new(status: :refused, code: 409, ack: Delivery::ASK_UNAVAILABLE)

      private def forward_unavailable = DeliverResult.new(status: :refused, code: 409, ack: Delivery::FORWARD_UNAVAILABLE)

      # Whether another chi session's tool sent it (ask_session, forward): only
      # to a worker that knows its sender.
      private def from_session?(client_id) = ClientId.session?(client_id) || ClientId.forward?(client_id)

      private def pair_unavailable
        DeliverResult.new(status: :refused, code: 409, ack: Delivery::PAIR_UNAVAILABLE)
      end

      # Surely not in: +detail+ says so.
      private def timed_out(detail)
        DeliverResult.new(status: :timeout, via: :bridge, ack: { "error" => "worker_timeout", "detail" => detail })
      end

      # Posted and not confirmed: it may be in.
      private def arrival_unknown(same_id)
        DeliverResult.new(status: :timeout, via: :bridge, ack: Arrival.unknown_ack(Arrival.unknown_words(same_id: same_id)))
      end

      # A post without a 202 or a refusal, and no file may carry the message
      # (a participant's, another session's question): what +reply+ tells
      # (nil: the connection broke).
      private def unconfirmed_post(reply, same_id)
        return arrival_unknown(same_id) if reply.nil? || Arrival.unknown?(reply)

        timed_out(reply.status == 413 ? Arrival::TOO_LARGE : Arrival::NOT_SAVED)
      end

      # The session's WorkerPresence, its owner read through +manager+ (a
      # stand-in's #session_owner is optional: then none).
      private def delivery_presence(manager, session_id, state_dir)
        owner = Degrade.call(:worker, "owner_unreadable", sid: session_id) { manager.session_owner(session_id, state_dir: state_dir) }
        WorkerPresence.read(session_id, state_dir: state_dir, owner: owner)
      end
    end

    extend DeliveryPart
  end
end
