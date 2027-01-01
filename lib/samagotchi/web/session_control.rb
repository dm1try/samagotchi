# frozen_string_literal: true

require_relative "../bridge_client"
require_relative "../client_id"
require_relative "../command_intake"
require_relative "../delivery"
require_relative "../image_store"
require_relative "../known_input"
require_relative "../plugin/reply"
require_relative "../private_run"
require_relative "../prompt_history"
require_relative "../reply_for"
require_relative "../schedules"
require_relative "../session"
require_relative "../session_command_catalog"
require_relative "../session_inbox"
require_relative "../session_lifecycle"
require_relative "../session_manager"
require_relative "../session_paths"
require_relative "../worker_link"
require_relative "../worker_presence"
require_relative "qr"
require_relative "request_body"
require_relative "../turn_flow"

module Samagotchi
  module Web
    # The owner's routes that act on a session's worker: answer or dismiss
    # its question, run a command, send a turn (and its images), cancel, stop
    # a task, dequeue a queued turn, what it could stop and stop it
    # (handle_session_holds, handle_stop_holds — the page's Stop asks about
    # these first), stop, restart, archive, unarchive and delete
    # (handle_question_answer … handle_delete), with the refusals they answer (owned_by_one_shot, owned_by_tui, archive_refused). Included in App:
    # its ROUTES name the handlers, and its helpers (json_response,
    # error_response, parse_json, request_body, relay, not_live,
    # bridge_error, reply_detail, worker_timeout, bridge_client,
    # live_bridge_client, session_owner, record_history, …) and ivars
    # (@manager, @session_class, @state_dir, @hub) answer. A participant's
    # turn goes to ParticipantAccess (handle_participant_turn). See
    # docs/architecture.md (chi web's routes) and docs/internals/remote-sessions.md.
    module SessionControl
      # An uploaded image may be this big before it is downscaled.
      MAX_IMAGE_UPLOAD_BYTES = 20 * 1024 * 1024

      IMAGE_NAME_RE = /\A[0-9a-f]{16}\.(png|jpe?g|gif|webp)\z/

      IMAGE_TYPES = { "png" => "image/png", "jpg" => "image/jpeg", "jpeg" => "image/jpeg", "gif" => "image/gif",
                      "webp" => "image/webp" }.freeze

      # POST /stop waits this long for the worker to let go of the session
      # when the body names no wait (the page's Stop: it shows the stop at
      # once, and a Rack thread isn't held for it). A CLI through --remote
      # sends its own, SessionManager::STOP_WAIT at most, so chi sessions
      # stop waits as long as here.
      STOP_WAIT_SECONDS = 2.0

      # A task id as TaskRuntime.generate_task_id makes it.
      TASK_ID = /\A\d{14}-\h{8}\z/

      private

      def handle_question_answer(req, id)
        session = @session_class.load(id, state_dir: default_state_dir) rescue nil
        return session_not_found(id) unless session

        # Relayed to the Bridge, which takes up to its MAX_BODY_BYTES.
        body = parse_json(request_body(req, RequestBody::BRIDGE_BODY_LIMIT))
        return error_response(400, "invalid_json", "invalid JSON body") unless body.is_a?(Hash)

        qid = body["id"]
        return error_response(400, "missing_fields", "id is required") if qid.to_s.strip.empty?

        # reply_for: the answering surface's (a thin client's, ReplyFor). One
        # without detail may not answer an approval, a spending question or
        # a user-only option (ReplyFor#answers?): 403, nothing relayed.
        begin
          answering = ReplyFor.parse(body["reply_for"])
        rescue ReplyFor::Invalid => e
          return error_response(400, "invalid_answer", e.message)
        end
        pending = session.pending_question
        if answering && pending && pending.id.to_s == qid.to_s && !answering.answers?(pending)
          return json_response(403, ReplyFor::NEEDS_DETAIL)
        end

        # wait: a thin client's answer that also waits for what comes next
        # (AskRoutes#answered_wait), its start read before the answer goes in.
        wait, error = answer_wait_option(body)
        return error if error

        start = answer_wait_start(id, session, qid) if wait
        return session_not_found(id) if wait && !start

        # The pending turn's surface, from its saved opener (the running
        # turn's checkpoint copy until its first boundary), read before the
        # answer goes in: its reply is shaped for it (#answered_wait).
        reply_for = ReplyFor.of_latest_turn(session.messages) if wait

        # client_id: only chi answer's (a parent agent's answer, which the
        # worker holds to its guardrails.parent_answers) is passed on; any
        # other is dropped, so a forward can only tighten (an answer never
        # passes for the user's own by it).
        client_id = body["client_id"] == ClientId::CLI_ANSWER ? ClientId::CLI_ANSWER : nil
        request = once_more_on_late do |client|
          client.answer(id: qid, selected: body["selected"], freeform: body["freeform"], client_id: client_id)
        end
        # With wait, the relay answers :answered / :not_pending and the wait
        # runs after it: relay's rescues are the answer's, not the wait's.
        relayed = relay(id, bridge_client(id), request, what: "the answer was not sent", cant: "answer questions") do |reply|
          case reply.status
          when 200
            @hub&.resolve_question(id, question_id: qid)
            next :answered if wait

            json_response(200, { status: "answered", session_id: id, id: qid })
          # Another client answered first (or the question was cancelled).
          when 409
            next :not_pending if wait

            error_response(409, "question_not_pending", reply_detail(reply, "question not pending"))
          when 400 then error_response(400, "invalid_answer", reply_detail(reply, "answer rejected"))
          # The worker's guardrails.parent_answers refused a parent's option.
          when 403 then json_response(403, { error: "parent_answer_refused", reason: reply.json&.dig("reason"),
                                             detail: reply_detail(reply, "the worker refused that option") })
          end
        end
        relayed.is_a?(Symbol) ? answered_wait(req, id, qid, start, wait, answered: relayed == :answered, client_id: client_id, reply_for: reply_for) : relayed
      end

      # A request to the worker sent once more when the worker dropped it as
      # past its deadline (408), as chi answer does on this machine
      # (SessionAccess::Local#answer); a second 408 is #relay's 504
      # worker_timeout. The question stays open either way.
      def once_more_on_late
        lambda do |client|
          reply = yield client
          reply.status == 408 ? yield(client) : reply
        end
      end

      # Leave the pending question unanswered (the card's Dismiss). A question
      # only exists while its worker waits on it, so this needs a live bridge.
      def handle_question_dismiss(req, id)
        body = parse_json(request_body(req))
        return error_response(400, "invalid_json", "invalid JSON body") unless body.is_a?(Hash)

        qid = body["id"].to_s
        return error_response(400, "missing_fields", "id is required") if qid.strip.empty?

        # As an answer's: only chi answer's own id is passed on.
        client_id = body["client_id"] == ClientId::CLI_ANSWER ? ClientId::CLI_ANSWER : nil
        request = once_more_on_late { |client| client.dismiss_question(id: qid, client_id: client_id) }
        relay(id, bridge_client(id), request, what: "the question was not dismissed", cant: "dismiss questions") do |reply|
          case reply.status
          when 200 then json_response(200, { status: "dismissed", session_id: id, id: qid })
          when 409
            # The step-limit question can't be left unanswered.
            code = reply.json&.dig("error") == "not_dismissable" ? "not_dismissable" : "question_not_pending"
            error_response(409, code, reply_detail(reply, "question not pending"))
          end
        end
      end

      # The owner's correction for a System 1 auto-allow. The Bridge checks
      # that the judgment belongs to this worker's session.
      def handle_system_one_wrong(req, id)
        body = parse_json(request_body(req))
        return error_response(400, "invalid_json", "invalid JSON body") unless body.is_a?(Hash)

        judgment_id = body["id"].to_s.strip
        return error_response(400, "missing_fields", "id is required") if judgment_id.empty?

        request = ->(client) { client.mark_system_one_wrong(judgment_id: judgment_id) }
        relay(id, bridge_client(id), request, what: "the System 1 judgment was not labelled",
              cant: "label System 1 judgments") do |reply|
          case reply.status
          when 200 then json_response(200, { status: "labelled", id: judgment_id })
          when 404
            error_response(404, "unknown_judgment", "unknown System 1 judgment") if reply.json&.dig("error") == "unknown_judgment"
          when 409 then error_response(409, "already_labelled", "System 1 judgment already has a label")
          when 400 then error_response(400, "invalid_judgment", reply_detail(reply, "invalid System 1 judgment"))
          end
        end
      end

      # A session command typed in the composer (/model, /models, !rollback,
      # !cmd, /more): the worker runs it (woken as for a turn) and every
      # UI gets its :command_ran. Needs the worker's Bridge: nothing queues a
      # command, so one whose worker isn't up in time is refused (App#worker_late).
      # held: true asks for a private command's answer in this reply (200
      # {status, output, field, reply}, 409 private_busy, 504
      # command_timeout), with values: its fields by name; chi web adds its
      # own web: facts (#held_web), never the body's. wake: false starts no
      # worker and waits for none (#unwoken_refusal).
      # send_id: the page's id for the line (#sent_input_id): sent again with
      # it, the command runs once, and one the session knows wakes nothing.
      # resend: the page sends it by itself (after a reload): never to a
      # stopped or archived session.
      def handle_command(req, id)
        body = parse_json(request_body(req))
        return error_response(400, "invalid_json", "invalid JSON body") unless body.is_a?(Hash)

        line = body["line"].to_s.strip
        return error_response(400, "missing_fields", "line is required") if line.empty?

        enqueued_id = sent_input_id(req, body)
        return bad_send_id if enqueued_id == :bad

        resend = body["resend"] == true
        policy = SessionManager.send_policy(owner_sender(body), resend: resend)
        known = enqueued_id && SessionManager.known_delivery(id, enqueued_id: enqueued_id, digest: KnownInput.digest(line),
                                                                 policy: policy, resend: resend, state_dir: @state_dir, manager: @manager)
        return known.accepted? ? json_response(202, known.ack) : refused_delivery(known) if known

        # An archived session's command is refused before anything is woken:
        # the archive is its owner's, not the page's.
        if ArchiveStore.archived?(Session.session_dir(id, state_dir: default_state_dir))
          return error_response(409, "session_archived", "session #{id[0, 8]} is archived: unarchive it to run this command")
        end

        wake = body["wake"] != false
        # What a command from this sender may wake, as a turn's (deliver_turn):
        # a resend never undoes the owner's stop.
        if resend
          presence = WorkerPresence.read(id, state_dir: default_state_dir, owner: -> { session_owner(id) })
          return json_response(409, SessionManager::DeliverResult::STOPPED) if policy.decide(presence) == :stopped
        end

        if wake
          @manager.resume_session(id, state_dir: @state_dir)
        elsif (refused = unwoken_refusal(id))
          return refused
        end
        # card: a card's action; its command events say so (no echo).
        client_id = owner_sender(body)
        held = body["held"] == true
        request = lambda do |client|
          client.post_command(line: TurnFlow.line_for(line) { client.features }, client_id: client_id, card: body["card"] == true, held: held,
                              values: body["values"], web: (held_web(req) if held), wake: wake,
                              enqueued_id: (enqueued_id unless held))
        end
        client = wake ? live_bridge_client(id, within: @bridge_wait_timeout.to_f) : bridge_client(id)
        what = enqueued_id && !held ? WorkerLink::COMMAND_MAY_HAVE_RUN : WorkerLink::COMMAND_NOT_RUN
        relay(id, client, request, what: what, cant: "run commands", woken: wake) do |reply|
          next held_reply(line, reply) if held && HELD_STATUSES.include?(reply.status)

          case reply.status
          when 202
            answer = reply.json || { status: "accepted" }
            record_history(body, line) if PromptHistory.shell_line?(line) && !answer["known"]
            json_response(202, answer)
          when 409 then json_response(409, reply.json) if reply.json&.dig("error") == KnownInput::CONFLICT["error"]
          when 400
            # One of this chi's own commands the worker doesn't know: it runs an
            # older chi. command: which one, so a remote TUI names it as its
            # Bridge's own 400 unknown_command would (WebBridgeClient).
            name = reply.json&.dig("error") == "unknown_command" && SessionCommandCatalog.builtin_name(line)
            next older_worker_command(id, name) if name

            error_response(400, reply.json&.dig("error") || "unknown_command", reply_detail(reply, "not a session command"))
          end
        end
      rescue SessionManager::OwnedByTUI => e
        owned_by_tui(e)
      end

      # The input id of a line the page named (send_id, a UUID of its own):
      # nil without one, :bad for one that is no UUID (dropped in silence, a
      # repeat would run twice). The sender is part of it, so a participant
      # can't name the owner's line.
      def sent_input_id(req, body)
        given = body["send_id"]
        return nil if given.nil?
        return :bad unless SessionInbox.valid_enqueued_id?(given)

        SessionInbox.enqueued_id_for("page:#{principal(req).author || "owner"}:#{given.downcase}")
      end

      def bad_send_id = error_response(400, "bad_send_id", "send_id must be a UUID")

      # A held command's answer and its own refusals, as they are (a public
      # command's keep relay's mapping); 0: the worker left (a restart, a
      # crash) while the asker waited, its answer lost (PrivateRun.cut_words,
      # named by the line's first word: never its values).
      HELD_STATUSES = [0, 200, 403, 409, 504].freeze
      # A reply's secret keys as the worker builds them (Plugin::Reply.build_secret): drawn_reply drops any other.
      SECRET_KEYS = Plugin::Reply::SECRET_KEYS.map(&:to_s).freeze

      def held_reply(line, reply)
        return error_response(503, "not_live", PrivateRun.cut_words(line[/\A\S+/])) if reply.status.zero?

        body = reply.json || {}
        body = body.merge("reply" => drawn_reply(body["reply"])) if reply.status == 200 && body["reply"].is_a?(Hash)
        json_response(reply.status, body)
      end

      # A held answer's reply (Plugin::Reply's wire) as the page draws it:
      # its body and warning as markdown's HTML (body_html, warn_html, as a
      # card's), and the secret's QR code (qr_svg) when it asks for one. The
      # secret keeps only Plugin::Reply's keys: the page draws qr_svg as
      # HTML, so only this chi web's own QR code may be there.
      def drawn_reply(reply)
        drawn = reply.merge("body_html" => card_body_html(reply["body"].to_s), "warn_html" => card_body_html(reply["warn"].to_s))
        secret = reply["secret"]
        return drawn unless secret.is_a?(Hash)

        secret = secret.slice(*SECRET_KEYS)
        drawn = drawn.merge("secret" => secret)
        return drawn unless secret["qr"] == true && secret["text"].is_a?(String)

        svg = QR.try_svg(secret["text"])
        svg ? drawn.merge("secret" => secret.merge("qr_svg" => svg)) : drawn
      end

      # What a held command's link is built from (AskerLink): this chi web's
      # public URL and identity header, where the request reached it, and
      # lan as the invite route answers it; never the page's body.
      def held_web(req)
        { origin: @public_url&.origin, identity_header: @public_url&.identity_header, base: participant_base(req),
          lan: !@lan.nil? || !@public_url.nil? }
      end

      # wake: false's answer, from the session's files only: nil for a live
      # worker (relay), else the refusal. Never resume_session nor a wait
      # (bridge_client, not live_bridge_client): a look starts nothing. A
      # scratch session is its terminal's (as every command there), asked
      # before the lifecycle: its worker reads live.
      def unwoken_refusal(id)
        session = Session.summary_from_file(SessionPaths.session_file(id, state_dir: default_state_dir))
        return owned_by_tui(SessionManager::ScratchSession.new(id)) if session&.scratch

        reading = SessionLifecycle.read(id, state_dir: default_state_dir)
        answer = UNWOKEN.fetch(reading.state)
        case answer
        when :relay then nil
        when :stopped then json_response(409, { error: "not_running", stopped: true, state: reading.state.to_s })
        when :tui then owned_by_tui(SessionManager::OwnedByTUI.new(id))
        when :absent then error_response(404, "unknown_session", "no session #{id[0, 8]}")
        when :not_live then not_live(id)
        when :archived then error_response(409, "session_archived", "session #{id[0, 8]} is archived: unarchive it to use this")
        when :skew
          words = reading.presence.link.short_message
          json_response(409, { error: "worker_newer", detail: words, message: words, state: "skew" })
        else json_response(409, { error: answer.to_s, state: reading.state.to_s })
        end
      end

      # wake: false's answer per lifecycle state (SessionLifecycle::STATES,
      # every one; a spec keeps the two the same).
      UNWOKEN = { live: :relay, idle: :not_running, leaving: :not_running, stopped: :stopped, stopping: :stopped,
                  booting: :starting, starting: :starting, stopped_starting: :starting, tui_owned: :tui,
                  absent: :absent, deleting: :not_live, booting_stuck: :not_live, skew: :skew,
                  archived: :archived, archived_starting: :archived }.freeze

      # Who sent the owner's turn or command: the body's client_id (the page
      # names its tab, chi --remote names chi send), or WEB_UNNAMED for an
      # owner's script that names none: named here, never a nil sender
      # (deliver_turn refuses it; CommandIntake would read it as a person's).
      def owner_sender(body)
        client_id = body["client_id"].to_s
        client_id.empty? ? ClientId::WEB_UNNAMED : client_id
      end

      # 501 not_supported for a builtin +name+ ("/title") the worker lacks.
      def older_worker_command(id, name)
        words = BridgeClient.stale_worker_message(id, cant: "run #{name}")
        json_response(501, { error: "not_supported", detail: words, message: words, command: name })
      end

      def handle_turn(req, id)
        # A participant's turn is relayed to the Bridge, which takes up to
        # its MAX_BODY_BYTES; the owner's may be a big piped chi send.
        cap = principal(req).grant ? RequestBody::BRIDGE_BODY_LIMIT : RequestBody::OWNER_TURN_BODY_LIMIT
        body = parse_json(request_body(req, cap))
        unless body.is_a?(Hash)
          return error_response(400, "invalid_json", "invalid JSON body")
        end
        # A participant's review turn: its own path, which takes from the
        # body only the prompt (ParticipantAccess#handle_participant_turn).
        return handle_participant_turn(req, id, body) if principal(req).grant

        prompt = body["prompt"]
        client_id = owner_sender(body)
        if prompt.to_s.strip.empty?
          return error_response(400, "missing_fields", "prompt is required")
        end

        # Core knows /share and /participants with no worker (their
        # fallbacks): refused before anything keeps the line, for every
        # session, as its Bridge would refuse a private command.
        refused = private_message_refusal(prompt.to_s)
        return refused if refused

        images = turn_images(id, body["images"])
        return error_response(400, "bad_images", images) if images.is_a?(String)

        delivery = body["delivery"]
        if (refused = Delivery.refusal(delivery))
          return error_response(400, refused[:error], refused[:detail])
        end

        refused = turn_refusal(id, body, prompt.to_s, images)
        return refused if refused

        # no_interrupt: an attached TUI's --no-interrupt (chi --remote --attach).
        # author: the principal's (nil for the owner), never the body's.
        # anchors: a Verify turn's claim, a Revise turn's draft (TurnAnchors).
        # follow: a chi --remote send to the head its resolve?head=1 named
        # (the page never sends it: a person on that page means that session).
        # send_id, resend: as a command's (#handle_command).
        enqueued_id = sent_input_id(req, body)
        return bad_send_id if enqueued_id == :bad

        result = SessionManager.deliver_turn(id, prompt: prompt.to_s, client_id: client_id, images: images,
                                                 delivery: delivery, no_interrupt: body["no_interrupt"] == true,
                                                 author: principal(req).author,
                                                 anchors: TurnAnchors.from_turn_route(body),
                                                 follow: body["follow"] == true,
                                                 **sent_by_page(enqueued_id, body),
                                                 state_dir: @state_dir, manager: @manager,
                                                 bridge: -> { live_bridge_client(id) })
        return refused_delivery(result) unless result.status == :accepted

        record_history(body, prompt) unless result.known?
        # via: bridge or file (the worker was gone: its input file), which
        # names the turn a remote chi send --wait follows (ReplyWait::Target).
        json_response(202, result.ack.merge("via" => result.via.to_s))
      rescue SessionManager::OwnedByTUI => e
        owned_by_tui(e)
      end

      # deliver_turn's keywords for a line the page named; none without an id.
      def sent_by_page(enqueued_id, body)
        { enqueued_id: enqueued_id, resend: (true if body["resend"] == true) }.compact
      end

      # A delivery that did not go in (POST …/turn's, POST …/ask's): the
      # worker's refusal as it answered it, 504 worker_timeout, or 500.
      def refused_delivery(result)
        case result.status
        when :refused then json_response(result.code, result.ack)
        when :timeout then turn_timeout_response(result)
        else error_response(500, "enqueue_failed", "could not write turn input")
        end
      end

      # 504 worker_timeout; +arrival+: "unknown" when the message may be in
      # (SessionManager::Arrival), for a chi --remote.
      def turn_timeout_response(result)
        error_response(504, "worker_timeout", result.detail, **{ arrival: result.ack["arrival"] }.compact)
      end

      # 400 private_command for a message that is a private command core
      # knows with no worker (a fallback's name): nothing is saved, no
      # input file, no prompt history (CommandIntake.message_refusal).
      # @return [Array, nil] the response, or nil to go on
      def private_message_refusal(prompt)
        refusal = CommandIntake.message_refusal(prompt)
        return nil unless refusal

        Log.warn(:web, "private_command_refused", place: "turn", command: SessionCommandCatalog.builtin_registry.command_name(prompt))
        error_response(400, CommandIntake::PRIVATE_COMMAND_ERROR, refusal)
      end

      # A turn refused before it goes in, as chi send refuses it on its own
      # machine: a chi send line #parent_gate refuses (the session's own
      # parent_answers), and with check_vision: true images to a model known
      # not to take them (422 no_vision). The page sends neither.
      # @return [Array, nil] the response, or nil to go on
      def turn_refusal(id, body, prompt, images)
        vision = body["check_vision"] == true && !images.empty?
        return nil unless vision || ClientId.parent_line?(body["client_id"])

        session = @session_class.load(id, state_dir: default_state_dir)
        refused = parent_gate(prompt, client_id: body["client_id"], values: [session.parent_answers])
        return refused if refused

        vision ? vision_refused(session.model_name, session.model_typed) : nil
      end

      # A turn's images as [{file:, name:}] (refs to uploads already in the
      # session's images/), or a String saying what's wrong. Never a path.
      def turn_images(id, raw)
        return [] if raw.nil?

        session_dir = image_session_dir(id)
        return Session::NotFound.new(id).message unless session_dir

        ImageStore.check_refs(session_dir, raw)
      end

      # The session's folder, or nil for an id that isn't one.
      def image_session_dir(id)
        return nil unless App::SESSION_ID_RE.match?(id.to_s)

        @session_class.load(id, state_dir: default_state_dir)
        Session.session_dir(id, state_dir: default_state_dir)
      rescue ArgumentError
        nil
      end

      # POST /api/sessions/:id/images: the raw image as the body (a paste or
      # a drop), ?name= for its file name. Stored like any other image
      # (converted, downscaled); answers the ref the turn then names.
      # A participant's upload is theirs (ParticipantImages).
      def handle_image_upload(req, id)
        session_dir = image_session_dir(id)
        return session_not_found(id) unless session_dir
        return participant_image_upload(req, id, session_dir) if principal(req).grant

        bytes = image_upload_bytes(req)
        return error_response(413, "too_large", bytes.message) if bytes.is_a?(RequestBody::BodyTooLarge)

        ref = ImageStore.ingest(session_dir, bytes: bytes, name: upload_name(req), source: "user")
        json_response(201, ref)
      rescue ImageStore::Error => e
        error_response(422, "bad_image", e.message)
      end

      # An upload's body, or the BodyTooLarge when it is over
      # MAX_IMAGE_UPLOAD_BYTES (by its Content-Length or what came).
      # Rescued here, not left to App#route's 413: the participant's path
      # (ParticipantImages#participant_upload) audits its refusal as
      # too_large, and its own rescue StandardError would audit a raised one
      # as internal_error.
      def image_upload_bytes(req)
        request_body(req, MAX_IMAGE_UPLOAD_BYTES, what: "an image").b
      rescue RequestBody::BodyTooLarge => e
        e
      end

      # An upload's ?name=, a base name without control characters; "image"
      # without one.
      def upload_name(req)
        name = File.basename(req.GET["name"].to_s).gsub(/[[:cntrl:]]/, "")[0, 120]
        name.empty? ? "image" : name
      end

      # GET /api/sessions/:id/images/<hash>.<ext>: a stored image (only
      # raster types; never svg), for the page's thumbnails. A participant
      # reads only an image they uploaded (ParticipantImages), never
      # cached; any other is the 404 an unknown file gets.
      def handle_image(req, id, name)
        session_dir = image_session_dir(id)
        return not_found(path: "images/#{name}") unless session_dir && IMAGE_NAME_RE.match?(name.to_s)

        participant = !principal(req).grant.nil?
        return not_found(path: "images/#{name}") if participant && !participant_owns_image?(req, session_dir, name)

        path = File.join(session_dir, ImageStore::DIR, name)
        return not_found(path: "images/#{name}") unless File.file?(path) && !File.symlink?(path)

        body = File.binread(path)
        [200, { "Content-Type" => IMAGE_TYPES.fetch(File.extname(name).delete(".")), "Content-Length" => body.bytesize.to_s,
                "X-Content-Type-Options" => "nosniff", "Cache-Control" => participant ? "no-store" : "private, max-age=86400" },
         [body]]
      end

      # The Bridge decides the reason (Bridge::CANCEL_REASONS; anything
      # else is manual) and the reply echoes its choice. No reason: user.
      # Transition hold: worker-side (Bridge-only: the live worker's turn).
      def handle_cancel(req, id)
        @session_class.load(id, state_dir: default_state_dir)
        # Any turn with stop_any_turn; else only one's own (the route's
        # stop_own_turn).
        return participant_cancel(req, id) unless principal(req).permits?(:stop_any_turn)

        parsed = parse_json(request_body(req))
        reason = (parsed["reason"] if parsed.is_a?(Hash)).to_s.strip
        reason = "user" if reason.empty?

        turn_id = (parsed["turn_id"] if parsed.is_a?(Hash)).to_s.strip
        request = ->(client) { turn_id.empty? ? client.cancel(reason: reason) : client.cancel(reason: reason, turn_id: turn_id) }
        relay_cancel(id, request)
      end

      # The cancel's relay to the worker and its answers (the owner's and a
      # participant's, ParticipantAccess#participant_cancel).
      def relay_cancel(id, request)
        relay(id, bridge_client(id), request, what: "the turn was not cancelled", cant: "cancel turns") do |reply|
          case reply.status
          when 202
            json_response(202, { status: "cancel_requested", session_id: id, reason: reply.json&.dig("reason"), via: "bridge" })
          when 409
            if reply.json&.dig("error") == "turn_mismatch"
              json_response(409, { error: "turn_mismatch", detail: "the running turn is not the one named", session_id: id })
            else
              # No active turn to cancel.
              json_response(409, { error: "not_running", detail: "no active turn to cancel", session_id: id })
            end
          end
        end
      end

      # The stop-task button: the worker stops the task as the user
      # (Bridge#handle_task_stop) and its task_wait returns. Its own 404
      # (not this conversation's task) and 409 (already ended, or
      # not_verified: chi can't confirm its process) pass through;
      # a 404 from a worker without the route is the stale worker's 501.
      def handle_task_stop(_req, id, task_id)
        return error_response(400, "invalid_task_id", "not a task id: #{task_id.to_s[0, 80]}") unless TASK_ID.match?(task_id)

        @session_class.load(id, state_dir: default_state_dir)
        request = ->(client) { client.stop_task(task_id) }
        relay(id, bridge_client(id), request, what: "the task was not stopped", cant: "stop tasks") do |reply|
          body = reply.json || {}
          case reply.status
          when 200 then json_response(200, { status: body["status"], stop_reason: body["stop_reason"], task_id: task_id, session_id: id })
          when 404 then (error_response(404, "task_not_found", "no task #{task_id} in this conversation") if body["error"] == "task_not_found")
          when 409 then json_response(409, { error: body["error"] || "not_running", status: body["status"], task_id: task_id, session_id: id })
          end
        end
      end

      # POST /api/sessions/:id/command/stop {command_id}: the Stop on a
      # running `!cmd`'s bubble and a remote terminal's Ctrl-C
      # (Bridge#handle_command_stop). 202 stop_requested, 409 not_running
      # (it ended meanwhile); the rest as every relay.
      def handle_command_stop(req, id)
        @session_class.load(id, state_dir: default_state_dir)
        parsed = parse_json(request_body(req))
        command_id = (parsed["command_id"] if parsed.is_a?(Hash)).to_s.strip
        return error_response(400, "missing_fields", "command_id required") if command_id.empty?

        request = ->(client) { client.stop_command(command_id) }
        relay(id, bridge_client(id), request, what: "the command was not stopped", cant: "stop commands") do |reply|
          case reply.status
          when 202 then json_response(202, { status: "stop_requested", command_id: command_id, session_id: id })
          when 409 then json_response(409, { error: "not_running", command_id: command_id, session_id: id })
          end
        end
      end

      # POST /api/sessions/:id/turn/:enqueued_id/dequeue {client_id?}: the ×
      # on a queued bubble takes the message back before it runs
      # (Bridge#handle_dequeue_turn). Straight to the live worker, never
      # through deliver_turn: a removal must not wake one, and a stopped
      # worker's queued file is the next worker's (503 not_live). 200
      # {status, enqueued_id, prompt}; 409 already_started / not_queued and
      # 404 unknown_enqueued_id pass through; the rest as every relay.
      def handle_dequeue_turn(req, id, enqueued_id)
        @session_class.load(id, state_dir: default_state_dir)
        parsed = parse_json(request_body(req))
        client_id = (parsed["client_id"] if parsed.is_a?(Hash))
        # Without stop_any_turn (the route's stop_own_turn), only one's own
        # queued turns, by chi web's record of who sent each (never a body's
        # client id).
        unless (who = principal(req)).permits?(:stop_any_turn)
          return not_permitted_for(req, who) unless own_turn?(who.grant, id, enqueued_id)

          # Only echoed in the worker's turn_dequeued (no shim: an older
          # worker's echo of it is a cosmetic mismatch).
          client_id = ClientId.participant(who.grant.id)
        end

        request = ->(client) { client.dequeue(enqueued_id: enqueued_id, client_id: client_id) }
        relay(id, bridge_client(id), request, what: "the message was not removed", cant: "remove queued messages") do |reply|
          body = reply.json || {}
          case reply.status
          when 200 then json_response(200, { status: body["status"], enqueued_id: enqueued_id, prompt: body["prompt"].to_s, session_id: id })
          when 409 then json_response(409, { error: body["error"] || "already_started", detail: body["detail"], enqueued_id: enqueued_id, session_id: id }.compact)
          when 404
            json_response(404, { error: "unknown_enqueued_id", enqueued_id: enqueued_id, session_id: id }) if body["error"] == "unknown_enqueued_id"
          end
        end
      end

      # GET /api/sessions/:id/holds: what this session's worker could stop
      # right now (its Bridge's GET holds: reminders, the background tasks a
      # finish wake watches and the user's own `!` ones that still run, the
      # delegate children with a live worker), so the page's Stop can ask about
      # them before TERMed-ing the worker. 200 {session_id, holds: [], schedules: []} — holds always a
      # list: with no live worker, a worker from before the route, or one that
      # didn't answer there is nothing to ask about, and Stop stays one tap as
      # it was. +schedules+ ([{id, title}], Schedules.waiting_on) are the
      # enabled schedules whose target this session is, which every tick skips
      # while it is stopped: read from the files, so in every 200 here (no
      # worker, the worker's answer, the rescue), and a key of its own, never
      # a holds entry (an older page would draw it as something to stop).
      def handle_session_holds(_req, id)
        @session_class.load(id, state_dir: default_state_dir)
        schedules = Schedules.waiting_on(id, state_dir: default_state_dir)
        client = bridge_client(id)
        return json_response(200, { session_id: id, holds: [], schedules: schedules }) unless client

        status, json = client.get("holds")
        holds = status == 200 && json.is_a?(Hash) ? json["holds"] : nil
        json_response(200, { session_id: id, holds: holds.is_a?(Array) ? holds : [], schedules: schedules })
      rescue SystemCallError, IOError, SocketError
        json_response(200, { session_id: id, holds: [], schedules: schedules || Schedules.waiting_on(id, state_dir: default_state_dir) })
      end

      # POST /api/sessions/:id/holds/stop: the sheet's "Stop all" — the worker
      # stops everything the user can stop (Bridge#handle_holds_stop) before
      # today's Stop TERMs it. 200 {status: "stopped", session_id, stopped:
      # {reminders:, tasks:, delegates:}}; 503 no live worker, 501 a worker
      # from before the route, 504/502 as every relay (the page says which
      # thing it could not stop and stops the session anyway).
      def handle_stop_holds(_req, id)
        @session_class.load(id, state_dir: default_state_dir)
        request = ->(client) { client.stop_holds }
        relay(id, bridge_client(id), request, what: "nothing was stopped", cant: "stop what the session runs") do |reply|
          next unless reply.status == 200

          stopped = reply.json&.dig("stopped")
          json_response(200, { status: "stopped", session_id: id, stopped: stopped || {} })
        end
      end

      # POST /api/sessions/:id/stop {wait?}: 200 {status: "stopped",
      # session_id, released}: released, whether the worker let go of the
      # session within the wait (STOP_WAIT_SECONDS, or the body's seconds up
      # to SessionManager::STOP_WAIT: chi sessions stop's two wordings); 409
      # owned_by_tui; 409 stop_held (another change held the session's
      # transition lock: a continue naming its new link, a delete or an
      # archive at once, a short hold past the stop's wait;
      # SessionTransition::Busy, its words, and the kind and successor_id
      # it is built from).
      def handle_stop(req, id)
        # Bounded, so a Rack thread isn't held long; a worker still exiting
        # after it just means an immediate resume finds it (rare).
        released = @manager.stop_session(id, state_dir: @state_dir, wait: stop_wait(req))
        @hub&.touch(id)
        json_response(200, { status: "stopped", session_id: id, released: released == true })
      rescue SessionManager::OwnedByTUI => e
        owned_by_tui(e)
      rescue SessionTransition::Busy => e
        refusal_response(409, "stop_held", e, session_id: id, kind: e.kind&.to_s, successor_id: e.successor_id)
      end

      # The body's wait (a number of seconds), capped at
      # SessionManager::STOP_WAIT; STOP_WAIT_SECONDS without one.
      def stop_wait(req)
        body = parse_json(request_body(req, 4096))
        wait = body["wait"] if body.is_a?(Hash)
        wait.is_a?(Numeric) && wait.positive? ? [wait, SessionManager::STOP_WAIT].min : STOP_WAIT_SECONDS
      end

      # POST /api/sessions/:id/restart: hand the session to a new worker on
      # the newest chi installed (SessionManager.restart_session). 200
      # {status: "restarted", session_id, from_version, version} (version nil:
      # the new worker is still starting; its bridge_up follows), with
      # was_stopped: true when a stopped session was started again; 409
      # {error: "held" | "not_running" | "unsupported" | "failed", reason, detail} in words (a stopped
      # worker: held, reason stopped, its pid; a stop marked and the body
      # {start_stopped: false} (an agent's chi --remote): held, reason
      # stop_marked; a stopping worker that didn't leave: held, reason
      # still_stopping; deleting: held, reason deleting); 409
      # owned_by_tui; 404. Without that body (the page's Restart, a
      # person's chi --remote) a stopped session is started again.
      def handle_restart(req, id)
        body = parse_json(request_body(req, 4096))
        start_stopped = !(body.is_a?(Hash) && body["start_stopped"] == false)
        result = @manager.restart_session(id, state_dir: @state_dir, client_id: ClientId::WEB_RESTART,
                                              start_stopped: start_stopped)
        @hub&.touch(id)
        body = { status: "restarted", session_id: id, from_version: result.from_version, version: result.version }
        body[:was_stopped] = true if result.was_stopped
        json_response(200, body)
      rescue SessionManager::RestartRefused => e
        error = %i[not_running unsupported failed].include?(e.reason) ? e.reason.to_s : "held"
        # detail: for the person at the page (its next step); message: the words alone.
        refusal_response(409, error, e, detail: e.words_for(agent: false), reason: e.reason.to_s, session_id: id,
                                        version: e.version, holds: e.holds, pid: e.pid)
      rescue SessionManager::OwnedByTUI => e
        owned_by_tui(e)
      end

      # POST /api/sessions/:id/archive: hide it (and its delegates) from the
      # lists, keep it for good. A live idle worker is stopped first; a turn
      # running in it or a delegate, a one-turn chi run's session and a scratch one
      # are refused (409). Background tasks it or a delegate started that
      # still run: 409 tasks_running (with +sessions+, how many the archive
      # hides), unless the body says {stop_tasks: true} (then stopped first;
      # the 200 names them, #task_fields). With {tasks: [ids]} too only
      # those are stopped, and a running one not named refuses (the sheet's
      # tap: #running_tasks_policy).
      def handle_archive(req, id)
        body = parse_json(request_body(req, 4096))
        body = {} unless body.is_a?(Hash)
        result = @manager.archive_session(id, state_dir: @state_dir, wait: STOP_WAIT_SECONDS,
                                              running_tasks: running_tasks_policy(body["stop_tasks"], body_tasks(body)))
        (result.archived + result.discarded).each { |sid| @hub&.touch(sid) }
        json_response(200, { status: "archived", session_id: result.id, archived: result.archived,
                             stopped: result.stopped, discarded: result.discarded,
                             **task_fields(result.to_h) })
      rescue SessionManager::OwnedByTUI => e
        owned_by_one_shot(id, e)
      rescue SessionManager::ArchiveRefused => e
        archive_refused(e)
      end

      # POST /api/sessions/:id/unarchive: back to the lists, delegates too.
      def handle_unarchive(_req, id)
        result = @manager.unarchive_session(id, state_dir: @state_dir)
        result[:unarchived].each { |sid| @hub&.touch(sid) }
        json_response(200, { status: "unarchived", session_id: result[:id], unarchived: result[:unarchived] })
      end

      # DELETE /api/sessions/:id?force=true: the session for good. With
      # force a live worker is stopped first (the page sends it: its confirm
      # says so); without it a live worker's session is refused, 409
      # worker_running, as chi sessions delete without --force. A one-turn chi run's
      # session is always refused. Background tasks the delete's sessions
      # started that still run: 409 tasks_running, unless ?stop_tasks=true
      # (then stopped first; the 200 names them, #task_fields); with
      # &tasks=<id,id> only those (#running_tasks_policy). Every session's
      # stopped delegates go with it (SessionManager::DELEGATES).
      def handle_delete(req, id)
        result = @manager.delete_session(id, state_dir: @state_dir, stop: truthy_param?(req.GET["force"]),
                                             wait: STOP_WAIT_SECONDS, revive_previous: true, refuse_continuing: true,
                                             expect: req.GET["expect"],
                                             running_tasks: running_tasks_policy(req.GET["stop_tasks"], query_tasks(req)))
        touch_deleted(result[:id], result)
        json_response(200, { status: "deleted", session_id: result[:id], stopped: result[:stopped],
                             unarchived: Array(result[:unarchived]), moved_back: Array(result[:moved_back]),
                             deleted: Array(result[:deleted] || [result[:id]]), left_running: Array(result[:left_running]),
                             **task_fields(result) })
      rescue SessionManager::OwnedByTUI => e
        owned_by_one_shot(id, e)
      rescue SessionManager::DeleteRefused => e
        delete_refused(e)
      end

      # DELETE /api/sessions/:id/chain?force=&stop_tasks=&tasks=: every link
      # of the chain with their delegates (SessionManager.delete_chain).
      # Query-only.
      def handle_delete_chain(req, id)
        result = @manager.delete_chain(id, state_dir: @state_dir, stop: truthy_param?(req.GET["force"]),
                                           wait: STOP_WAIT_SECONDS, expect: req.GET["expect"],
                                           running_tasks: running_tasks_policy(req.GET["stop_tasks"], query_tasks(req)))
        touch_deleted(id, result)
        json_response(200, { status: "deleted", session_id: id, deleted: result[:deleted], left: result[:left],
                             left_running: result[:left_running], unarchived: result[:unarchived],
                             stopped: result[:stopped], cut_off: result[:cut_off], refusal: result[:refusal],
                             **task_fields(result) })
      rescue SessionManager::OwnedByTUI => e
        owned_by_one_shot(e.session_id, e)
      rescue SessionManager::DeleteRefused => e
        delete_refused(e)
      end

      # GET /api/sessions/:id/delete_plan: what the delete sheet shows for
      # any session (SessionChain::Delete::Preview: the plan and the
      # refusals the delete itself runs, each choice's delegates, running
      # tasks and workers); {chained: false, link} for one in no chain (an
      # older page asked only for a chained one). A folder whose session
      # file is gone answers too, as the delete still takes it. One shared
      # session-row snapshot serves the link and chain choices; Links lists
      # on its own. Each call read-only checks the session's continue lock.
      # No query or body read; no-store (json_response's).
      def handle_delete_plan(_req, id)
        sd = @state_dir || Session.default_state_dir
        on_disk = File.exist?(Session.session_file(id, state_dir: sd)) || Dir.exist?(Session.session_dir(id, state_dir: sd))
        return unknown_session(id) unless on_disk

        require_relative "../session_chain/delete_preview"
        json_response(200, SessionChain::Delete::Preview.call(id, state_dir: @state_dir))
      end

      # The hub hears every session a delete changed: deleted, back in the
      # lists, moved back to the previous link, left running without a parent.
      def touch_deleted(id, result)
        return unless @hub

        ids = [id, *result[:deleted], *result[:unarchived], *result[:moved_back], *result[:left_running]]
        ids.compact.uniq.each { |sid| @hub.touch(sid) }
      end

      # A user's delete or archive: refused on running tasks (REFUSE), or,
      # asked to (+stop_tasks+: the page's sheet, --stop-tasks), stopped by
      # "user". +named+ (task ids, the ones the sheet showed) makes the stop
      # take only those and refuse on another that runs (Policy.stop's
      # only); nil stops whatever runs. Without +stop_tasks+ it is ignored.
      def running_tasks_policy(stop_tasks, named = nil)
        policies = SessionManager::RunningTasks::Policy
        truthy_param?(stop_tasks) ? policies.stop(by: "user", only: named) : policies::REFUSE
      end

      # The body's tasks as ids, nil when not given; anything but a list of
      # strings names none (so the stop refuses on any task that runs).
      def body_tasks(body)
        return nil unless body.key?("tasks")

        body["tasks"].is_a?(Array) ? body["tasks"].grep(String) : []
      end

      # ?tasks=<id,id> as ids ([] for an empty one), nil when not given.
      def query_tasks(req)
        return nil unless req.GET.key?("tasks")

        req.GET["tasks"].to_s.split(",").map(&:strip).reject(&:empty?)
      end

      # The 200's tasks_stopped, tasks_not_stopped and tasks_ended (each
      # [{session_id, id, command}], empty unless the tasks were stopped).
      def task_fields(result)
        %i[tasks_stopped tasks_not_stopped tasks_ended].to_h { |key| [key, Array(result[key]).map(&:to_wire)] }
      end

      # The 409 tasks_running's own fields: +op+ ("delete" or "archive"),
      # the tasks ({running, unverified, unreadable}), whether the worker
      # was stopped, a chain's links (the words name them).
      def tasks_running_fields(error, op)
        links = error.respond_to?(:links) ? error.links : []
        fields = { op: op, tasks: error.tasks.to_wire, worker_stopped: error.worker_stopped, stopped_worker: error.stopped_worker,
                   links: (links unless links.empty?) }
        fields[:stopped_workers] = error.stopped_workers if error.respond_to?(:stopped_workers) && !error.stopped_workers.empty?
        fields
      end

      # 409 with the refusal's reason as its code, and what a remote client
      # raises it again from (ids, the schedule; tasks_running's tasks).
      def delete_refused(error)
        return delete_tasks_refused(error) if error.reason == :tasks_running

        detail = error.reason == :still_stopping ? "#{error.message}; try again in a moment" : error.message
        # A moved delegate that can't go back: whether the page can stop it
        # (its "Stop its worker, then delete"), as the refusal saw it.
        if error.reason == :delegate_unmovable
          require_relative "../session_chain/delete"
          stoppable = SessionChain::Delete.stoppable?(error.ids, @state_dir || Session.default_state_dir)
        end
        refusal_response(409, error.reason.to_s, error, detail: detail, session_id: error.session_id,
                                                        reason: error.reason.to_s, ids: error.ids.empty? ? nil : error.ids,
                                                        schedule_id: error.schedule_id, stoppable: stoppable)
      end

      def delete_tasks_refused(error)
        refusal_response(409, "tasks_running", error, session_id: error.session_id, reason: "tasks_running",
                                                      **tasks_running_fields(error, "delete"))
      end

      # 409 owned_by_tui in the words a refused archive, delete or continue
      # shows (stop, restart, a turn and a command show OwnedByTUI's own).
      def owned_by_one_shot(id, error = nil)
        named = SessionManager::OwnedByTUI.new(id)
        error ||= named
        refusal_response(409, "owned_by_tui", error, detail: named.message, session_id: error.session_id)
      end

      # 409 owned_by_tui in OwnedByTUI's own words (stop, restart, a turn, a
      # command); scratch: true for a chi scratch session
      # (SessionManager::ScratchSession), which a remote client raises again.
      def owned_by_tui(error)
        scratch = error.is_a?(SessionManager::ScratchSession) || nil
        refusal_response(409, "owned_by_tui", error, session_id: error.session_id, scratch: scratch)
      end

      # 409 scratch, tasks_running (#tasks_running_fields) or busy (every
      # other reason: a turn, a queued prompt, an open step-limit question,
      # in it or a delegate, +busy_id+), with the reason for a remote client.
      # tasks_running, not busy: an older chi --remote then says chi web's
      # words, not "a turn is running".
      def archive_refused(error)
        if error.reason == :tasks_running
          return refusal_response(409, "tasks_running", error, session_id: error.session_id, reason: "tasks_running",
                                                               sessions: error.sessions,
                                                               **tasks_running_fields(error, "archive"))
        end

        refusal_response(409, error.reason == :scratch ? "scratch" : "busy", error, session_id: error.session_id,
                                                                                  reason: error.reason.to_s, busy_id: error.busy_id)
      end
    end
  end
end
