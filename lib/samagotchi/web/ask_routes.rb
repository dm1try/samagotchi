# frozen_string_literal: true

require "delegate"
require "json"
require_relative "../bridge_client"
require_relative "../agent_caller"
require_relative "../client_id"
require_relative "../command_intake"
require_relative "../reply_wait"
require_relative "../session"
require_relative "../session_command_catalog"
require_relative "../session_inbox"
require_relative "../speaker"
require_relative "../turn_flow"
require_relative "../session_access/ask"
require_relative "../session_access/exchange"
require_relative "../session_access/exchange/token"
require_relative "../reply_for"
require_relative "../turn_anchors"
require_relative "ask_answer"
require_relative "ask_follow"
require_relative "client_socket"
require_relative "last_ask"
require_relative "request_body"

module Samagotchi
  module Web
    # The thin-client routes (docs/thin-clients.md): POST …/ask (one
    # message, its answer in one call: SessionAccess::Ask), a wait token for
    # POST …/wait (#handle_token_wait), wait: on POST …/answer
    # (#answer_wait_option, #answered_wait) and a create's token
    # (#create_token). Included in App through SessionAccessRoutes; its
    # helpers (json_response, body_hash, wait_result_json, busy_json,
    # parent_gate, owned_by_tui, refused_delivery, record_history, …) answer.
    module AskRoutes
      include AskFollow
      include AskAnswer

      # One ask answers within this many seconds from its request's start,
      # whatever it waits for (a continue in flight, the Bridge of a worker
      # starting, the wait's slice): a proxy or a Shortcut with a 60 s limit
      # is safe. The post to a live worker draws on it too (#ask_bridge), but
      # never under POST_FLOOR, so a call ends within about 44 s.
      ASK_MAX_SECONDS = 35.0
      # The shortest read a post to a live worker gets (#ask_bridge),
      # however little of the deadline is left: a healthy but loaded worker
      # still reads the message in time.
      POST_FLOOR = 8.0
      # The fewest seconds the post's body deadline leaves before its read
      # times out (BridgeClient's deadline_margin): a worker that took the
      # turn just in time still has that long to answer 202, so a 504 means
      # it was not taken.
      POST_MARGIN = 2.5
      # A wait route answers within this many seconds (status timeout); the
      # client asks again until its own --timeout. SessionAccessRoutes'
      # (which includes this module) too.
      WAIT_MAX_SECONDS = 30.0
      # GET /api/info's feature: this chi web has the ask route, wait
      # tokens, the answer's wait and the create's token.
      ASK_FEATURE = "ask"
      # GET /api/info's feature: POST /api/sessions/last/ask (LastAsk).
      ASK_LAST_FEATURE = "ask_last"
      # A line a worker may run as a session command (#ask_request_id): a
      # / name (Registry::UNKNOWN_COMMAND_WORD's shape, which every
      # built-in a worker runs and a bundle's COMMAND_NAME fits) followed by
      # whitespace or nothing, so "/Users/x/a.rb fails" is a message. A !
      # line is the shell's.
      COMMAND_SHAPE = %r{\A/[A-Za-z][A-Za-z0-9_-]*(?:\s|\z)}
      # An ask's request_id: 1 to 128 printable ASCII characters.
      REQUEST_ID = /\A[\x21-\x7e]{1,128}\z/
      # The wait body's own fields, which a token replaces.
      TOKEN_EXCLUDES = %w[cursor baseline turn queued ended_before owner_grace].freeze

      # The ask's backend: chi web's sessions (SessionAccess::Local),
      # delivering through chi web's own manager and Bridge as POST …/turn
      # does (the same Bridge wait and give-ups), and waiting at its poll
      # interval. One per request.
      class AskAccess < SimpleDelegator
        def initialize(access, manager:, bridge:, poll_interval: nil)
          super(access)
          @manager = manager
          @bridge = bridge
          @poll_interval = poll_interval
        end

        def deliver_turn(id, **)
          __getobj__.deliver_turn(id, **, manager: @manager, bridge: -> { @bridge.call(id) })
        end

        def wait_reply(id, **options)
          options = { poll_interval: @poll_interval }.merge(options) if @poll_interval
          __getobj__.wait_reply(id, **options)
        end
      end

      private

      # POST /api/sessions/:id/ask {prompt, timeout, queue, client_id,
      # request_id, reply_for}: the message delivered (to a chain's newest link; a
      # running session queues it as its own turn unless queue is false) and
      # its answer waited for, all within ASK_MAX_SECONDS. A request_id (a
      # message's, not a command's) names its turn: a retry whose turn the
      # session knows waits on it again, nothing sent and no second history
      # line (SessionAccess::Ask#call). A reply_for (ReplyFor.parse: a name
      # or the values) rides a message's turn as its anchor (a line the
      # Bridge runs as a command, #runs_as_command?: kept in hand only). 200 wait_result_json's fields +
      # session_id (+ asked, the id given, when another link ran it; +
      # token when the status is timeout: POST …/wait {token} goes on; +
      # request_id when one was given); 200 {status: command} for a session
      # command. 404 not_found, 400 ambiguous_id / invalid_ask, 409 busy /
      # waiting / continuing / owned_by_tui / enqueued_id_conflict (the
      # same request_id, another prompt), the turn route's delivery
      # refusals, 503 server_stopping.
      def handle_ask(req, id)
        # One deadline from the request's start: the gate, the continue
        # waits, the Bridge wait and the slice all draw on it.
        deadline = ask_clock + ASK_MAX_SECONDS
        asked_at = Time.now
        body = body_hash(req) or return error_response(400, "invalid_json", "invalid JSON body")
        # `last` (LastAsk): the session the owner last asked, resolved here
        # (the route's gates saw the address: a participant's is a 404).
        if (last = id == LastAsk::ADDRESS)
          id = LastAsk.target(state_dir: default_state_dir, turn: ask_turn_id(body["request_id"])) or return error_response(404, "not_found", LastAsk::NOT_FOUND)
        end

        prompt, client_id, options, reply_for, error = ask_fields(body, id: id)
        return error if error

        gated = ask_gate(id, prompt, client_id)
        return gated if gated

        if last
          answered = answer_heard(req, prompt, client_id, options, reply_for, asked_at, deadline)
          return answered if answered

          LastAsk.remember(ask_turn_id(options[:request_id]), LastAsk::Sent.new(session: id), state_dir: default_state_dir)
        end
        outcome = run_ask(id, prompt: prompt, client_id: client_id, options: options, deadline: deadline, body: body)
        record_last(outcome, client_id, asked_at)
        unheard = unheard_response(req, id, outcome, reply_for) if last && !ClientId.parent_line?(client_id)
        unheard || asked_response(req, id, outcome, client_id, request_id: options[:request_id], reply_for: reply_for)
      rescue SessionManager::OwnedByTUI => e
        owned_by_tui(e)
      end

      # An ask's body read whole (#ask_request, #ask_reply_for, the turn's
      # anchor): [prompt, client_id, options, reply_for, nil] or [nil, nil,
      # nil, nil, a 400 response]. +id+: the session asked, which a
      # UI-only command's refusal names (nil: none yet, "ID").
      def ask_fields(body, id:)
        prompt, client_id, options, error = ask_request(id, body)
        return [nil, nil, nil, nil, error] if error

        reply_for, error = ask_reply_for(body)
        return [nil, nil, nil, nil, error] if error

        options[:anchors] = TurnAnchors.new(reply_for: reply_for) if reply_for && !runs_as_command?(prompt, client_id)
        [prompt, client_id, options, reply_for, nil]
      end

      # The ask itself (SessionAccess::Ask through chi web's manager and
      # Bridge, all within +deadline+), its history line recorded unless it
      # was refused or rebound to a turn already known.
      # @return [SessionAccess::Ask::Reply, Ran, Refused] the outcome
      def run_ask(id, prompt:, client_id:, options:, deadline:, body:)
        bridge = ->(sid) { ask_bridge(sid, deadline) }
        access = AskAccess.new(session_access, manager: @manager, bridge: bridge, poll_interval: @wait_poll_interval)
        stopping = -> { !@server_running.call }
        exchange = SessionAccess::Exchange.new(access, continuing_wait: [SessionAccess::Exchange::CONTINUING_WAIT,
                                                                         ASK_MAX_SECONDS].min, cancelled: stopping)
        outcome = SessionAccess::Ask.new(access, exchange: exchange)
                                    .call(id, prompt: prompt, client_id: client_id, cap: (deadline - ask_clock).clamp(0.0..),
                                              cancelled: stopping, **options)
        record_history(body, prompt) unless outcome.is_a?(SessionAccess::Ask::Refused) || rebound?(outcome)
        outcome
      end

      # Whether the ask was a retry: its request_id's turn was known already.
      def rebound?(outcome) = outcome.is_a?(SessionAccess::Ask::Reply) && outcome.rebound

      # The turn an ask with this request_id runs as (SessionAccess::Ask).
      def ask_turn_id(request_id)
        SessionInbox.enqueued_id_for("ask:#{request_id}") if request_id.is_a?(String) && REQUEST_ID.match?(request_id)
      end

      # The session an answered ask ran in as the owner's `last`
      # (LastAsk.record): not a refused ask's, nor a line a parent agent
      # or chi send sent (ClientId.parent_line?).
      def record_last(outcome, client_id, asked_at)
        return if outcome.is_a?(SessionAccess::Ask::Refused) || ClientId.parent_line?(client_id)

        LastAsk.record(outcome.session_id, state_dir: default_state_dir, asked_at: asked_at, retried: rebound?(outcome))
      end

      # A json_response triple re-rendered with +extra+ keys added (its own
      # keys win: an ask's session_id is where it ran) and +status+ in place
      # of its own when given.
      def with_fields(response, status: nil, **extra)
        code, _headers, chunks = response
        json_response(status || code, JSON.parse(chunks.join).merge(extra.transform_keys(&:to_s)) { |_key, own, _new| own })
      end

      # The ask's body read: [prompt, client_id, {queue:, timeout:,
      # request_id:}, nil] or [.., a 400 response].
      def ask_request(id, body)
        return [nil, nil, nil, error_response(400, "missing_fields", "prompt is required")] unless body["prompt"].is_a?(String)

        prompt = SessionInbox.checked_text(body["prompt"], noun: "message")
        if (entry = SessionCommandCatalog.ui_only_entry(prompt))
          words = SessionCommandCatalog.ui_only_refusal(entry.name, id, runner: "ask")
          return [nil, nil, nil, error_response(400, "local_command", words)]
        end

        timeout = body.fetch("timeout", WAIT_MAX_SECONDS)
        unless timeout.is_a?(Numeric) && timeout.positive?
          return [nil, nil, nil, error_response(400, "invalid_ask", "timeout is positive seconds")]
        end

        queue = body.fetch("queue", true)
        return [nil, nil, nil, error_response(400, "invalid_ask", "queue is true or false")] unless [true, false].include?(queue)

        client_id = body["client_id"]
        return [nil, nil, nil, error_response(400, "invalid_ask", "client_id is a string")] unless client_id.nil? || client_id.is_a?(String)

        request_id, error = ask_request_id(body, prompt)
        return [nil, nil, nil, error] if error

        options = { queue: queue, timeout: [timeout, WAIT_MAX_SECONDS].min }
        options[:request_id] = request_id if request_id
        [prompt, ask_sender(client_id, prompt), options, nil]
      rescue SessionInbox::NoteRejected => e
        [nil, nil, nil, error_response(400, "invalid_prompt", e.message)]
      end

      # The body's reply_for: [nil or a ReplyFor, nil] or [nil, a 400
      # invalid_ask]. A name is resolved here (config.yml's surfaces:, read
      # now), so the session saves values: a later config edit leaves old
      # turns as they were.
      def ask_reply_for(body)
        [ReplyFor.parse(body["reply_for"]), nil]
      rescue ReplyFor::Invalid => e
        [nil, error_response(400, "invalid_ask", e.message)]
      end

      # Whether the Bridge runs +prompt+ from +sender+ as a session command
      # or a shell line (Bridge#handle_post_turn's rule: the registry's
      # command? and CommandIntake.allowed?), so a turn's anchor would be
      # dropped: an unknown /word ("/tmp is full, what now?") is a message
      # and keeps it. chi web knows the built-ins only, so a bundle's command
      # carries the anchor too, which the worker ignores as it runs it.
      def runs_as_command?(prompt, sender)
        SessionCommandCatalog.builtin_registry.command?(prompt) && CommandIntake.allowed?(sender)
      end

      # A line a worker may run as a session command or a shell line, by its
      # shape (COMMAND_SHAPE): a request_id is refused for it (#ask_request_id),
      # a bundle's command included.
      def command_line?(prompt)
        line = prompt.strip
        line.start_with?("!") || COMMAND_SHAPE.match?(line)
      end

      # The body's request_id: [nil or it, nil] or [nil, a 400]. A session
      # command never runs as a turn of that id (the Bridge's command path
      # takes none), so a retry would run it again: refused. Any line the
      # worker may run as one, by its shape (COMMAND_SHAPE): chi web can't
      # see a bundle's commands, which only the worker's registry has.
      def ask_request_id(body, prompt)
        request_id = body["request_id"]
        return [nil, nil] if request_id.nil?
        unless request_id.is_a?(String) && REQUEST_ID.match?(request_id)
          return [nil, error_response(400, "invalid_ask", "request_id is 1 to 128 printable ASCII characters")]
        end

        if command_line?(prompt)
          return [nil, error_response(400, "invalid_ask", "request_id is for messages, not session commands")]
        end

        [request_id, nil]
      end

      # Who asks: the owner (WEB_UNNAMED) unless the body names a sender
      # (owner_sender's rule); a parent agent's /more yes sent as
      # cli:send or an agent's id (ClientId.parent_line?) goes in as
      # cli:answer, as chi send sends it (the worker holds that one to
      # guardrails.parent_answers).
      def ask_sender(client_id, prompt)
        sender = owner_sender({ "client_id" => client_id })
        TurnFlow.continue_yes?(prompt) ? AgentCaller.continue_id(sender) : sender
      end

      # A parent agent's line refused before anything is sent, as POST
      # …/turn refuses it (#parent_gate), held to the parent_answers of the
      # session asked and of its chain's newest link (where it goes).
      # @return [Array, nil] the response, or nil to go on
      def ask_gate(id, prompt, client_id)
        return nil unless ClientId.parent_line?(client_id)

        asked = session_access.resolve(id)
        ids = [asked, session_access.head(asked).id].uniq
        sessions = ids.select { |sid| File.file?(Session.session_file(sid, state_dir: default_state_dir)) }
        values = sessions.map { |sid| session_access.show(sid).parent_answers }
        # No session left to read: config.yml's value alone (fail closed),
        # as SendCommand::ParentGate#target_values falls back.
        values = [nil] if values.empty?
        parent_gate(prompt, client_id: client_id, values: values)
      rescue ArgumentError # degrade-ok: no such session, or a prefix of several: the ask's own answer says which
        nil
      end

      # The ask's answer for an Ask value (+request_id+ echoed when given:
      # the client sees this chi web used it), shaped for +reply_for+ (the
      # request's: a /more yes's too, which opens no message), its token
      # carrying it for the next wait.
      def ask_response(id, outcome, request_id: nil, reply_for: nil)
        case outcome
        when SessionAccess::Ask::Ran then json_response(200, { status: "command", session_id: outcome.session_id })
        when SessionAccess::Ask::Refused then ask_refused(id, outcome, reply_for: reply_for)
        else
          result = outcome.result
          return error_response(503, "server_stopping", "chi web is stopping; wait again") if result.status == :canceled

          json = wait_result_json(result, session_access.parent_strategy(outcome.session_id), reply_for: reply_for)
                 .merge(session_id: outcome.session_id)
          json = follow(outcome.session_id, result, reply_for, json)
          json[:asked] = outcome.asked if outcome.asked && outcome.asked != outcome.session_id
          json[:token] = SessionAccess::Exchange::Token.carrying(outcome.token, reply_for) if outcome.token
          json[:request_id] = request_id if request_id
          json_response(200, json)
        end
      end

      # #ask_response as it goes out to the client of +req+ (#spoken).
      def asked_response(req, id, outcome, client_id, request_id: nil, reply_for: nil)
        response = ask_response(id, outcome, request_id: request_id, reply_for: reply_for)
        spoken(req, outcome.session_id, outcome.result, reply_for, client_id: client_id) if outcome.is_a?(SessionAccess::Ask::Reply)
        response
      end

      # A wait's +result+ goes out as an answer with +reply_for+: the
      # question it asks is what the owner hears now (LastAsk.hear), which
      # their next ask of `last` may answer; an answer that asks nothing
      # takes its place. Not for an agent's ask (+client_id+), nor when the
      # client is gone: nobody heard it. A timeout is no answer yet.
      def spoken(req, id, result, reply_for, client_id: nil)
        return if reply_for.nil? || %i[timeout canceled].include?(result.status)
        return if ClientId.parent_line?(client_id) || !ClientSocket.open?(req.env)

        LastAsk.hear(id, (result.question.id if heard?(result, reply_for)), state_dir: default_state_dir)
      end

      # Whether +result+ asks the owner something in words: not a question a
      # full screen answers, nor one an agent's turn asks (a token doesn't
      # say who waits with it).
      def heard?(result, reply_for)
        return false unless result.status == :waiting_for_answer && SpokenAnswer.question(result.question, reply_for)

        opener = Array(result.session&.messages).reverse_each.find { |message| Speaker.turn_prompt?(message) }
        !ClientId.parent_line?(opener && opener[:client_id])
      end

      # Neutral words for a Busy, not chi send's flags.
      ASK_BUSY_WORDS = { "busy" => "a turn is running: ask with queue, or wait for it",
                         "waiting" => "a question waits for an answer" }.freeze

      # An ask of `last` refused because a question waits which the owner
      # hasn't heard: the question is what the error says, so the next ask
      # can answer it (#answer_heard); nil for any other outcome.
      def unheard_response(req, id, outcome, reply_for)
        question = outcome.busy&.question if outcome.is_a?(SessionAccess::Ask::Refused)
        return nil unless question && reply_for

        asked = SpokenAnswer.question(question, reply_for)
        return nil unless asked || !reply_for.answers?(question)

        words = asked ? SpokenAnswer.asks(Projects.folder_name(session_access.show(outcome.session_id)), asked) : reply_for.needs_detail_text(question)
        response = ask_refused(id, outcome, reply_for: reply_for, words: "#{SpokenAnswer::NOT_SENT} #{words}")
        LastAsk.hear(outcome.session_id, question.id, state_dir: default_state_dir) if asked && ClientSocket.open?(req.env)
        response
      end

      def ask_refused(id, refused, reply_for: nil, words: nil)
        case refused.kind
        when :canceled then error_response(503, "server_stopping", "chi web is stopping; ask again")
        when :unknown
          error = refused.error
          return refusal_response(400, "ambiguous_id", error, ids: error.ids) if error.is_a?(Session::AmbiguousId)

          session_not_found(id)
        when :continuing then refusal(409, "continuing", refused.message, session_id: refused.session_id)
        when :private_command then error_response(400, CommandIntake::PRIVATE_COMMAND_ERROR, refused.message)
        when :busy
          words ||= ASK_BUSY_WORDS.fetch(refused.busy.error)
          json = busy_json(refused.busy).merge(detail: words, message: words)
          json[:question] = question_json(refused.busy.question, reply_for) if refused.busy.question
          json_response(409, json.merge(needs_detail_fields(reply_for, refused.busy.question)))
        else refused_delivery(refused.result)
        end
      end

      # POST /api/sessions/:id/wait {token, timeout}: the wait a token holds
      # (an ask's, a create's, an answer's), for at most WAIT_MAX_SECONDS.
      # The URL's id may be a prefix. 200 wait_result_json's fields +
      # session_id (+ token, the same, while the status is timeout); 400 invalid_wait for a token that isn't one,
      # another session's, a token beside the wait's own fields, or a
      # participant's; 503 server_stopping.
      def handle_token_wait(req, id, body)
        # A token's wait is the rest of an ask (or a create's, an answer's):
        # the ask action's, which a participant's role doesn't hold.
        unless principal(req).permits?(:ask)
          return error_response(400, "invalid_wait", "a participant's wait takes a turn, not a token")
        end
        if TOKEN_EXCLUDES.any? { |key| ![nil, false].include?(body[key]) }
          return error_response(400, "invalid_wait", "token or the wait's fields, not both")
        end

        timeout = body["timeout"]
        unless timeout.nil? || (timeout.is_a?(Numeric) && timeout.positive?)
          return error_response(400, "invalid_wait", "timeout is positive seconds")
        end

        # The URL's id may be a prefix (as the ask's): resolved first (no
        # such session, or several: session_route's 404).
        session_id, = SessionAccess::Exchange::Token.load(body["token"])
        full = session_access.resolve(id)
        return error_response(400, "invalid_wait", "the token is another session's wait") unless session_id == full

        token_wait_response(req, full, body["token"], [timeout || WAIT_MAX_SECONDS, WAIT_MAX_SECONDS].min)
      rescue SessionAccess::Exchange::Token::Invalid => e
        error_response(400, "invalid_wait", e.message)
      end

      # The wait +token+ holds, in its session +full+, for up to +seconds+;
      # +extra+: fields the answer carries too.
      def token_wait_response(req, full, token, seconds, **extra)
        _, target = SessionAccess::Exchange::Token.load(token)
        reply_for = SessionAccess::Exchange::Token.reply_for(token)
        result = plain_exchange.wait(full, target, timeout: seconds, **wait_extras)
        return error_response(503, "server_stopping", "chi web is stopping; wait again") if result.status == :canceled

        json = wait_result_json(result, session_access.parent_strategy(full), reply_for: reply_for).merge(session_id: full)
        json = if reply_for && SessionAccess::Exchange::Token.followed?(token)
                 followed_json(json, full, target.turn, result, reply_for)
               else
                 follow(full, result, reply_for, json)
               end
        json[:token] = token if result.status == :timeout
        spoken(req, full, result, reply_for)
        json_response(200, { **json, **extra })
      end

      # The answer's wait: [seconds, nil] (nil seconds: none asked), or
      # [nil, a 400 response].
      def answer_wait_option(body)
        wait = body["wait"]
        return [nil, nil] if wait.nil? || wait == false
        return [nil, error_response(400, "invalid_wait", "wait is positive seconds")] unless wait.is_a?(Numeric) && wait.positive?

        [[wait, WAIT_MAX_SECONDS].min, nil]
      end

      # What an answer's wait reads before the answer goes in
      # (AnswerCommand's): the answered question is not the next thing.
      # @return [WaitStart, nil] nil: the session is gone
      def answer_wait_start(id, session, question_id)
        session_access.prepare_wait(id, session: session, question_id: question_id.to_s)
      rescue ArgumentError # degrade-ok: deleted meanwhile, the answer's 404
        nil
      end

      # POST …/answer with wait: the answer relayed (+answered+; false: the
      # question was answered elsewhere first, as chi answer still waits)
      # and what comes next, for up to +seconds+. 200 {status: answered |
      # not_pending, (answered_here: false,) session_id, id, reply:
      # {wait_result_json's fields, token while it is timeout}}. The answer
      # went in before the wait, so a wait that fails (chi web stopping, the
      # session deleted, its files unreadable) is still a 200: wait_error
      # {error: server_stopping | not_found | wait_failed, detail} in place
      # of reply (an answer retried would be 409). +reply_for+: the pending
      # turn's (its saved opener's, read before the answer went in), which
      # shapes the reply and rides its token. A reply that follows a
      # forwarded message (AskFollow) has a session_id of its own.
      def answered_wait(req, id, question_id, start, seconds, answered:, client_id: nil, reply_for: nil)
        head = answered ? { status: "answered" } : { status: "not_pending", answered_here: false }
        head = { **head, session_id: id, id: question_id }
        target = ReplyWait::Target.answer(start)
        result = plain_exchange.wait(id, target, timeout: seconds, **wait_extras)
        if result.status == :canceled
          return answer_wait_error(head, "server_stopping", "chi web is stopping; the answer went in")
        end

        reply = wait_result_json(result, session_access.parent_strategy(id), reply_for: reply_for)
        reply[:token] = SessionAccess::Exchange::Token.dump(id, target, reply_for: reply_for) if result.status == :timeout
        reply = follow(id, result, reply_for, reply)
        spoken(req, id, result, reply_for, client_id: client_id)
        json_response(200, { **head, reply: reply })
      rescue ArgumentError => e # deleted while waiting
        answer_wait_error(head, "not_found", e.message)
      rescue SystemCallError, IOError => e
        answer_wait_error(head, "wait_failed", "#{e.class}: #{e.message}")
      end

      def answer_wait_error(head, error, detail) = json_response(200, { **head, wait_error: { error: error, detail: detail } })

      # A create's 201 token, for a session started with its first turn
      # (first_turn_id): POST …/wait {token} answers that turn. {} for an
      # idle one.
      def create_token(session)
        turn = session.first_turn_id.to_s
        return {} if turn.empty?

        start = session_access.prepare_wait(session.id, session: (session if session.is_a?(Session)), created: true)
        target = ReplyWait::Target.first_message(start, nil, direct_turn: turn)
        { token: SessionAccess::Exchange::Token.dump(session.id, target) }
      end

      def plain_exchange = SessionAccess::Exchange.new(session_access)

      # The worker's Bridge client for an ask's delivery (App's
      # live_bridge_client, drawn from +deadline+): a worker starting is
      # waited for out of what is left, and the post's read is what is left
      # after that but MIN_SLICE, within POST_FLOOR..READ_TIMEOUT. The
      # client's body deadline is a share of that read (DEADLINE_SHARE, at
      # least POST_MARGIN short of it), so
      # a worker that reads the message late drops it (408
      # deadline_passed) rather than run it after the call gave up.
      # @param deadline [Numeric] ask_clock's seconds the call ends by
      # @return [BridgeClient, nil] nil: no live worker in time
      def ask_bridge(sid, deadline)
        link = worker_link(sid)
        link = await_worker_link(sid, timeout: [@bridge_wait_timeout.to_f, deadline - ask_clock].min.clamp(0.0..)) unless link.live?
        return nil unless link.live?

        read = (deadline - ask_clock - SessionAccess::Ask::MIN_SLICE).clamp(POST_FLOOR, BridgeClient::READ_TIMEOUT)
        link.client(sid, host: App::DEFAULT_HOST, read_timeout: read, deadline_margin: POST_MARGIN)
      end

      # The ask's deadline clock (the Exchange's: monotonic seconds).
      def ask_clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      def wait_extras = { poll_interval: @wait_poll_interval, cancelled: -> { !@server_running.call } }.compact
    end
  end
end
