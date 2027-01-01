# frozen_string_literal: true

require_relative "../session"
require_relative "../session_row"
require_relative "../session_access"
require_relative "../share_terms"
require_relative "../remotes"
require_relative "../reply_wait"
require_relative "../pending_question"
require_relative "../note_delivery"
require_relative "../session_inbox"
require_relative "../owner_lock"
require_relative "../context_sources"
require_relative "../bridge_client"
require_relative "../session_continue"
require_relative "../guardrails/parent_policy"
require_relative "../model_profile"
require_relative "../grants"
require_relative "http_transport"
require_relative "remote_peers"
require_relative "remote_stop"
require_relative "../chi_invocation"
require_relative "../client_id"
require_relative "../delivery"

module Samagotchi
  autoload :SessionManager, File.expand_path("../session_manager", __dir__)

  module SessionAccess
    # Another machine's sessions, through its chi web (the remote-sessions
    # plan): SessionAccess::Local's methods, each a request to the route of
    # the same name (Web::SessionAccessRoutes and the page's own), with the
    # remote's token as Authorization: Bearer. Results are Local's value
    # objects (SessionView and Created where Local hands out a Session), and
    # a refusal raises the exception Local's callee raises, built from the
    # fields chi web sends (its message is the same). A request that can't
    # be made, or a chi web without these routes, raises RemoteFailed naming
    # the remote. Waits and prefixes run on the server (plan D2); a wait
    # here asks again until it ends or the caller's own timeout passes.
    class Remote
      include RemotePeers
      include RemoteStop

      # The longest a wait route waits (Web::SessionAccessRoutes::
      # WAIT_MAX_SECONDS): each request asks for at most this.
      WAIT_SLICE = 30.0
      # chi web stopping mid-wait (503 server_stopping): asked again after
      # this, until the caller's own timeout.
      RETRY_AFTER = 1.0

      attr_reader :entry

      # @param entry [Remotes::Entry]
      # @param transport [#call] HTTPTransport by default; specs pass one
      #   that calls the Rack app in this process
      # @param clock [#call] the monotonic seconds a wait's deadline is
      #   counted on (specs pass their own)
      def initialize(entry, transport: nil, sleeper: ->(seconds) { sleep(seconds) },
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
        @entry = entry
        @transport = transport || HTTPTransport.new(entry)
        @sleeper = sleeper
        @clock = clock
        @strategies = {}
      end

      def inspect = "#<#{self.class.name} #{@entry.label}>"

      def remote? = true
      def name = @entry.name

      # Grants::PREFIX, without loading chi web.
      PARTICIPANT_PREFIX = "chp_"

      # Whether the token is a participant's (chi share's link), not the
      # owner's: their turns are queued review turns, their waits take only
      # a turn of theirs.
      def participant? = @entry.token.to_s.start_with?(PARTICIPANT_PREFIX)

      # The printed commands' spelling: chi --remote NAME.
      # @return [ChiInvocation]
      def invocation = ChiInvocation.new(remote: name)

      # Web::SessionAccessRoutes::FEATURE (GET /api/info's), without
      # loading chi web here.
      FEATURE = "session_commands"
      # Web::SessionAccessRoutes::ATTACH_FEATURE: the routes a remote
      # attached TUI needs (wake, worker).
      ATTACH_FEATURE = "remote_attach"

      # What GET /api/info's +reply+ says is wrong with +entry+'s chi web for
      # chi --remote, as the error to raise; nil when it will do (chi remote
      # add checks the same).
      # @return [RemoteFailed, nil]
      def self.info_problem(entry, reply)
        refused = access_error(entry, reply)
        return refused if refused
        unless reply.status == 200 && reply.json.is_a?(Hash) && reply.json["app"] == "chi-web"
          return RemoteFailed.new("#{entry.label}: not chi web (GET /api/info answered #{reply.status})")
        end
        return nil if Array(reply.json["features"]).include?(FEATURE)

        RemoteTooOld.new(too_old_message(entry, reply.json["version"]))
      end

      # By feature, not by a release number (that is the release's to
      # name): a chi without the routes, or without the one a command asks.
      def self.too_old_message(entry, version)
        "remote #{entry.name} runs chi #{version || "(unknown)"}, too old for this command through --remote: " \
          "update chi there (chi update)"
      end

      # The errors any route of +entry+'s chi web can answer, each its one
      # message: the token refused (401 unauthorized) or ended (401
      # token_revoked / token_expired / token_outdated), the LAN IP only (403 forbidden), a
      # participant's token on an owner's route (403 not_permitted) or over
      # its limits (429 too_many_turns / cap_reached). nil for any other
      # answer (chi remote add says the same).
      # @return [RemoteFailed, nil]
      def self.access_error(entry, reply)
        error = reply.error
        known = ACCESS_ERRORS.find { |klass| error == klass::CODE }
        return known.new(entry.label) if known

        case reply.status
        when 401 then AuthRefused.new("#{entry.label}: the token was refused (chi web's LAN link carries the current one: " \
                                      "chi remote add #{entry.name} #{entry.url} --token-file FILE)")
        when 403
          return nil unless error == "forbidden"

          ip = reply.json["detail"].to_s[/ and (\S+) are answered/, 1]
          AuthRefused.new("#{entry.label}: chi web answers its LAN IP only: use the LAN IP#{" #{ip}" if ip}, not a hostname")
        end
      end

      ACCESS_ERRORS = [TokenRevoked, TokenExpired, TokenOutdated, TokenBound, NotPermitted, TooManyTurns, CapReached].freeze

      # --- ids and sessions

      # @raise [Session::AmbiguousId]
      def resolve_id(given)
        reply = request(:get, "/api/sessions/resolve", query: { id: given.to_s })
        case reply.status
        when 200 then reply.json.fetch("id")
        when 404 then given.to_s
        else raise_refusal(reply)
        end
      end

      # @raise [Session::NotFound] no such session (Session::AmbiguousId: a
      #   prefix of several)
      def resolve(given)
        id = resolve_id(given)
        raise Session::NotFound, given if id == given.to_s && !exists?(id)

        id
      end

      # Where input for +id+ goes, as chi web resolves it there
      # (Local#head): GET /api/sessions/resolve?id=X&head=1. An older chi
      # web ignores head=1 and answers {id}, and a refusal (the session
      # gone since) is the send's to report: +id+ itself (:same, as before
      # it followed). A participant never
      # asks: their grant is for one session (:pinned).
      # @return [InboxDelivery::Resolved]
      def head(id)
        return InboxDelivery::Resolved.new(id: id, asked: id, via: :pinned) if participant?

        same = InboxDelivery::Resolved.new(id: id, asked: id, via: :same)
        reply = request(:get, "/api/sessions/resolve", query: { id: id.to_s, head: 1 })
        return same unless reply.status == 200

        json = reply.json
        via = HEAD_VIAS[json["via"]] if json.is_a?(Hash)
        return same unless via && Session.valid_id?(json["id"])

        InboxDelivery::Resolved.new(id: json["id"], asked: id, via: via)
      end

      # The ways resolve?head=1 answers (InboxDelivery::Resolved#via).
      HEAD_VIAS = { "same" => :same, "head" => :head, "continuing" => :continuing }.freeze

      # @return [SessionView]
      # @raise [ArgumentError] no such session
      def show(id)
        reply = request(:get, session_path(id), query: { brief: 1 })
        raise_refusal(reply) unless reply.status == 200

        view_of(reply.json["session"] || {}, reply.json["pending_question"])
      end

      # @return [OwnerLock::Owner, nil]
      def owner(id) = show(id).owner

      # The rows chi sessions list prints: chi web's summaries
      # (SessionRow#to_summary_h) read back as SessionRows.
      # @return [Array<SessionRow>]
      def summaries(live: false, cwd: nil, limit: nil, include_tests: true, project_root: nil, include_archived: false,
                    sort: nil, order: nil)
        query = { live: (1 if live), cwd: cwd, limit: limit, tests: (0 unless include_tests), dir: project_root,
                  archived: (1 if include_archived), sort: sort, order: order }
        reply = request(:get, "/api/sessions/summaries", query: query)
        raise_refusal(reply) unless reply.status == 200

        Array(reply.json).map { |row| SessionRow.from_summary_h(symbolize(row)) }
      end

      # --- create and send

      # @param spec [NewSession] its setup a SetupWords
      # @return [Created]
      def create(spec)
        require_feature!(BUNDLES_FEATURE) if spec.setup && !spec.setup.bundles.empty?
        reply = request(:post, "/api/sessions", body: create_body(spec))
        raise_refusal(reply) unless reply.status == 201

        json = reply.json
        Created.new(id: json.fetch("id"), model_warning: json["model_warning"], continues: json["continues"],
                    moved_children: json["moved"] || [], parent_answers_warning: json["parent_answers_warning"],
                    first_turn_id: json["first_turn_id"], notice_lines: Created.parse_notice_lines(json["notice_lines"]),
                    moved_context: ContextSources::Moved.from_h(json["moved_context"]))
      end

      # Whether a just-created session's worker came up within +timeout+
      # seconds: its owner lock, as the brief read names it (chi web's
      # create waited for its Bridge a bounded time already).
      def await_worker(id, timeout:)
        deadline = monotonic + timeout
        loop do
          return true if owner(id)&.worker?
          return false if monotonic >= deadline

          @sleeper.call(WORKER_POLL)
        end
      end

      WORKER_POLL = 0.1

      # Each image (an ImageStore ref stored in +from+) uploaded into the
      # session (POST …/images), as the refs a turn takes.
      def upload_images(id, refs, from:)
        refs.map do |ref|
          # both-keys: an image ref, symbols from a restored message and strings from a request's JSON
          file = (ref[:file] || ref["file"]).to_s
          name = (ref[:name] || ref["name"]).to_s # both-keys: as above
          reply = request(:post, "#{session_path(id)}/images", query: { name: name },
                                                               raw: File.binread(File.join(from.to_s, file)))
          raise_refusal(reply) unless reply.status == 201

          { file: reply.json.fetch("file"), name: reply.json["name"] || name }
        end
      end

      # Local#discard_images' counterpart: nothing. chi web has no route
      # to take an upload back, so a refused send's copies stay there
      # unused, as a web composer's removed upload does.
      def discard_images(_id, _refs) = nil

      # @return [SessionManager::DeliverResult]
      # @raise [SessionManager::OwnedByTUI]
      # @param follow [Boolean] +id+ is the head #head resolved: sent only
      #   when true (an older chi web ignores it and delivers as before)
      # @param anchors [TurnAnchors, Hash, nil] local-only (as Contract's words: BadRequest, exit 2): a
      #   non-empty one is refused before any request; nil or empty sends as before
      def deliver_turn(id, prompt:, client_id:, images:, delivery: nil, follow: false, anchors: nil)
        raise BadRequest.new("a turn's anchors run on this machine only: run it on #{name}", code: "local_only") unless anchors.nil? || TurnAnchors.from(anchors).empty?

        body = { prompt: prompt, client_id: client_id, history: false }
        body[:follow] = true if follow
        body[:images] = images.map { |ref| { file: ref[:file], name: ref[:name] } } unless images.empty?
        body[:check_vision] = true unless images.empty?
        body[:delivery] = delivery if delivery
        reply = request(:post, "#{session_path(id)}/turn", body: body)
        ack = reply.json.is_a?(Hash) ? reply.json : {}
        if reply.status >= 500 && !ack["arrival"] && SessionManager::Arrival.unknown?(reply)
          return SessionManager::DeliverResult.lost(name, ["HTTP #{reply.status}", ack["detail"]].compact.join(": "))
        end

        case reply.status
        when 202
          via = ack["via"] == "file" ? :file : :bridge
          SessionManager::DeliverResult.new(status: :accepted, via: via, ack: ack.except("via"))
        when 504 then SessionManager::DeliverResult.new(status: :timeout, ack: ack.slice("detail", "arrival"))
        when 409
          if ack["error"] == "owned_by_tui"
            # A chi scratch session (scratch: true; an older chi web sends none).
            raise SessionManager::ScratchSession, ack["session_id"] || id if ack["scratch"] == true

            raise SessionManager::OwnedByTUI, ack["session_id"] || id
          end

          SessionManager::DeliverResult.new(status: :refused, code: 409, ack: ack)
        when 404 then raise_refusal(reply)
        else
          return SessionManager::DeliverResult.new(status: :refused, code: reply.status, ack: ack) if (400..499).cover?(reply.status)

          SessionManager::DeliverResult.new(status: :failed, ack: ack)
        end
      rescue RemoteUnanswered => e
        SessionManager::DeliverResult.lost(name, e.message)
      end

      # @return [NoteDelivery::Result]
      # @raise [SessionInbox::NoteRejected]
      # --- participants (chi share)

      # @param id [String, nil] one session's, or every session's
      # @return [Array<ParticipantView>]
      def participants(id = nil)
        reply = request(:get, id ? "#{session_path(id)}/participants" : "/api/participants")
        raise_refusal(reply) unless reply.status == 200

        Array(reply.json["participants"]).map { |row| ParticipantView.from_h(row) }
      end

      # @param ttl [Integer, nil] seconds; nil: the grant's default
      # @param identity [String, nil] bind the grant to this email: only a
      #   chi web with bound grants (BOUND_FEATURE) is asked; an older one
      #   would ignore it and issue a grant anyone could open
      # @return [Invitation]
      # @raise [BadRequest] a bad name, ttl or identity, an archived
      #   session, an identity that chi web has no proxy to check
      # @raise [RemoteTooOld] an identity, and a chi web without bound grants
      def invite(id, name:, ttl: nil, cap: nil, identity: nil)
        require_feature!(BOUND_FEATURE) unless identity.nil?
        body = { name: name, ttl: ttl, cap: cap, identity: identity }.compact
        reply = request(:post, "#{session_path(id)}/participants", body: body)
        raise_refusal(reply) unless reply.status == 201

        json = reply.json
        participant = ParticipantView.from_h(json.fetch("participant"))
        check_bound!(id, participant, identity)
        Invitation.new(participant: participant, token: json.fetch("token"), link: json.fetch("link"),
                       lan: json["lan"] == true, warning: json["warning"], starting: json["starting"] == true)
      end

      # Web::App::BUNDLES_FEATURE: a create takes bundles (--bundle).
      BUNDLES_FEATURE = "on_demand_bundles"
      # Web::App::BOUND_FEATURE: POST …/participants takes an identity.
      BOUND_FEATURE = "bound_grants"
      # Web::App::CHAIN_DELETE_FEATURE: DELETE …/chain.
      CHAIN_DELETE_FEATURE = "chain_delete"
      # Web::App::STOP_TASKS_FEATURE: delete and archive take stop_tasks.
      STOP_TASKS_FEATURE = "stop_tasks"
      # Web::App::DELETE_PLAN_FEATURE: GET …/delete_plan answers for every
      # session, with each choice's delegates, tasks and workers.
      DELETE_PLAN_FEATURE = "delete_plan_all"

      # The header that chi web names the signed-in user in (GET
      # /api/info's proxy), nil when it has no such proxy, or is a chi
      # web from before it said.
      # @return [String, nil]
      def identity_header
        check_server!
        header = @proxy.is_a?(Hash) ? @proxy["identity_header"] : nil
        header.is_a?(String) && !header.empty? ? header : nil
      end

      # Revokes one participant (+participant+), a session's, or with no
      # +id+ every session's.
      # @return [Array<ParticipantView>] the ones it revoked
      def revoke_participants(id = nil, participant: nil)
        reply = request(:delete, id ? "#{session_path(id)}/participants" : "/api/participants",
                        query: { id: participant }.compact)
        raise_refusal(reply) unless reply.status == 200

        Array(reply.json["revoked"]).map { |row| ParticipantView.from_h(row) }
      end

      # @return [ParticipantView] the participant with their new cap
      # @raise [BadRequest] a cap out of range, or no such active participant
      def set_participant_cap(id, participant:, cap:)
        reply = request(:post, "#{session_path(id)}/participants/#{participant}/cap", body: { cap: cap })
        raise_refusal(reply) unless reply.status == 200

        ParticipantView.from_h(reply.json.fetch("participant"))
      end

      def note(id, text:, source:)
        reply = request(:post, "#{session_path(id)}/notes", body: { text: text, source: source })
        json = reply.json.is_a?(Hash) ? reply.json : {}
        # id: the link that has it, or refused it (a chi web before it names none: +id+).
        head = Session.valid_id?(json["id"]) ? json["id"] : id
        case reply.status
        when 200
          raise_refusal(reply) unless json["status"].is_a?(String)

          NoteDelivery::Result.new(id: head, asked: id, status: json["status"].to_sym, queued: json["queued"].to_i)
        when 409
          if json["error"] == "owned_by_tui"
            return NoteDelivery::Result.new(id: head, asked: id, status: :refused, queued: 0,
                                            scratch: json["scratch"] == true)
          end

          raise_refusal(reply)
        when 400
          raise SessionInbox::NoteRejected, json["detail"].to_s if json["error"] == "note_rejected"

          raise_refusal(reply)
        else raise_refusal(reply)
        end
      end

      # --- waiting for the reply

      # The pre-send state, read on the server (POST …/wait/prepare).
      # +session+ is the caller's read, unused here: the server reads its
      # own.
      # @return [WaitStart]
      def prepare_wait(id, session: nil, question_id: :pending, turn: nil, created: false)
        _ = session
        body = { turn: turn, created: created }
        body[:question_id] = question_id unless question_id == :pending
        reply = request(:post, "#{session_path(id)}/wait/prepare", body: body)
        raise_refusal(reply) unless reply.status == 200

        wait_start_of(reply.json)
      end

      # chi send --wait's busy check, on the server (the wait prepare
      # route's busy: true).
      # @return [SendCommand::Busy, nil]
      def busy(id, queue:, session: nil)
        _ = session
        reply = request(:post, "#{session_path(id)}/wait/prepare", body: { busy: true, queue: queue })
        return nil if reply.status == 200

        raise_refusal(reply) unless reply.status == 409 && %w[busy waiting].include?(reply.error)

        require_relative "../send_command/busy"
        SendCommand::Busy.new(error: reply.error, session_id: reply.json["session_id"] || id,
                              question: PendingQuestion.from_file(reply.json["question"]),
                              strategy: strategy_of(reply.json["parent_strategy"]))
      end

      # ReplyWait on the server, asked again each WAIT_SLICE until it ends
      # or +timeout+ passes. Each slice is a fresh ReplyWait there: a wait
      # binds its turn's id (a wake turn's too), so a settle between two
      # slices ends it by that id.
      # @return [ReplyWait::Result]
      # @raise [ArgumentError] the session is gone
      def wait_reply(id, cursor:, timeout:, baseline:, owner_grace: nil, turn: nil, queued: false, ended_before: false,
                     poll_interval: nil)
        _ = poll_interval
        deadline = timeout && (monotonic + timeout)
        body = { cursor: cursor, baseline: baseline&.to_h, turn: turn, queued: queued, ended_before: ended_before,
                 owner_grace: owner_grace }
        loop do
          left = deadline && (deadline - monotonic)
          return ReplyWait::Result.new(status: :timeout) if left && left <= 0

          reply = request(:post, "#{session_path(id)}/wait", body: body.merge(timeout: [left || WAIT_SLICE, WAIT_SLICE].min))
          if reply.status == 503 && reply.error == "server_stopping"
            @sleeper.call(RETRY_AFTER)
            next
          end
          raise_refusal(reply) unless reply.status == 200

          @strategies[id] = strategy_of(reply.json["parent_strategy"])
          result = result_of(reply.json)
          return result unless result.status == :timeout
        end
      end

      # What a parent may pick on the session's questions: the server's
      # (its config.yml tightened by the session's own), as its last wait
      # said, else the strictest.
      def parent_strategy(id) = @strategies[id] || Guardrails::ParentPolicy.strategy(Guardrails::ParentPolicy::HARD)

      # --- questions

      # The answer, through chi web to the session's worker. chi web's
      # answers mapped back to the Bridge's own (AnswerCommand reads those).
      # @param within [nil, Numeric] not cut here: chi web's route bounds its
      #   own tries, and a request cut short might still have answered (Local's
      #   cut is for an MCP host's 60 s limit on HTTP; this runs under stdio)
      # @return [BridgeClient::Response, nil] nil when no worker runs it
      def answer(id, question_id:, selected:, freeform:, client_id:, within: nil)
        bridge_reply(request(:post, "#{session_path(id)}/answer",
                             body: { id: question_id, selected: selected, freeform: freeform, client_id: client_id }))
      end

      def dismiss(id, question_id:, client_id: nil)
        bridge_reply(request(:post, "#{session_path(id)}/question/dismiss", body: { id: question_id, client_id: client_id }.compact))
      end

      # --- sessions

      # @return [SessionManager::Restarted] +start_stopped+ is always sent (chi web takes none as a person's: the page's)
      def restart(id, start_stopped: false)
        reply = request(:post, "#{session_path(id)}/restart", body: { start_stopped: start_stopped == true })
        raise_refusal(reply) unless reply.status == 200

        SessionManager::Restarted.new(session_id: reply.json["session_id"] || id, from_version: reply.json["from_version"],
                                      version: reply.json["version"], was_stopped: (true if reply.json["was_stopped"] == true))
      end

      # @return [SessionManager::ArchiveResult] the reply's lists coerced to arrays
      # @raise [RemoteTooOld] +stop_tasks+ and a chi web without STOP_TASKS_FEATURE
      def archive(id, stop_tasks: false)
        require_feature!(STOP_TASKS_FEATURE) if stop_tasks
        reply = request(:post, "#{session_path(id)}/archive", body: ({ stop_tasks: true } if stop_tasks))
        raise_refusal(reply) unless reply.status == 200

        SessionManager::ArchiveResult.new(id: reply.json["session_id"] || id, archived: Array(reply.json["archived"]),
                                          stopped: Array(reply.json["stopped"]), discarded: Array(reply.json["discarded"]),
                                          **task_fields(reply.json))
      end

      # The 200's tasks_stopped, tasks_not_stopped and tasks_ended as
      # RunningTasks::RunningTask lists ([] from a chi web without them).
      private def task_fields(json)
        %w[tasks_stopped tasks_not_stopped tasks_ended].to_h do |key|
          [key.to_sym, Array(json[key]).map { |task| SessionManager::RunningTasks::RunningTask.from_wire(task) }]
        end
      end

      # @return [Hash] {id:, unarchived:}
      def unarchive(id)
        reply = request(:post, "#{session_path(id)}/unarchive")
        raise_refusal(reply) unless reply.status == 200

        { id: reply.json["session_id"] || id, unarchived: Array(reply.json["unarchived"]) }
      end

      # @return [Hash] {id:, stopped:}
      # A chi web before chain_delete answers without unarchived,
      # moved_back, deleted and left_running (no revive, no undo, no D7
      # there): each reads as [].
      # @raise [RemoteTooOld] +stop_tasks+ and a chi web without STOP_TASKS_FEATURE
      def delete(id, force:, stop_tasks: false)
        require_feature!(STOP_TASKS_FEATURE) if stop_tasks
        reply = request(:delete, session_path(id), query: { force: (true if force), stop_tasks: (true if stop_tasks) })
        raise_refusal(reply) unless reply.status == 200

        { id: reply.json["session_id"] || id, stopped: reply.json["stopped"] == true,
          unarchived: ids_of(reply.json["unarchived"]), moved_back: ids_of(reply.json["moved_back"]),
          deleted: ids_of(reply.json["deleted"]), left_running: ids_of(reply.json["left_running"]),
          **task_fields(reply.json) }
      end

      # DELETE …/chain there (SessionManager.delete_chain's result).
      # @raise [RemoteTooOld] a chi web without it (an older one would answer 404)
      def delete_chain(id, force:, stop_tasks: false)
        require_feature!(CHAIN_DELETE_FEATURE)
        require_feature!(STOP_TASKS_FEATURE) if stop_tasks
        reply = request(:delete, "#{session_path(id)}/chain", query: { force: (true if force), stop_tasks: (true if stop_tasks) })
        raise_refusal(reply) unless reply.status == 200

        json = reply.json
        { id: json["session_id"] || id, deleted: ids_of(json["deleted"]), left: ids_of(json["left"]),
          left_running: ids_of(json["left_running"]), unarchived: ids_of(json["unarchived"]),
          stopped: ids_of(json["stopped"]), cut_off: json["cut_off"] == true, refusal: json["refusal"],
          **task_fields(json) }
      end

      # GET …/delete_plan there: what a delete would do now (chi sessions
      # delete --dry-run), nothing deleted.
      # @return [DeletePlan::Plan]
      # @raise [RemoteTooOld] a chi web without DELETE_PLAN_FEATURE (an
      #   older one answers a session in no chain without the plan)
      def delete_plan(id)
        require_feature!(DELETE_PLAN_FEATURE)
        reply = request(:get, "#{session_path(id)}/delete_plan")
        raise_refusal(reply) unless reply.status == 200

        DeletePlan.read(reply.json)
      end

      private def ids_of(value) = Array(value).select { |id| Session.valid_id?(id) }

      # --- context (a session's own sources: a project's are local only)

      # @return [ContextAdded]
      # @raise [ContextSources::Invalid] refused (a name taken, a bad one)
      def context_add(target, source)
        body = { name: source.name, why: source.why, hint: source.hint, added_by: source.added_by, movable: source.movable }
        source.push? ? body[:push] = true : body.merge!(cmd: source.cmd, every: source.every_seconds)
        reply = request(:post, "#{session_path(target.session_id)}/context", body: body.compact)
        context_added(reply)
        ContextAdded.new(name: source.name, movable_dropped: movable_dropped?(reply, source.movable))
      end

      # A URL through the remote's installed bundles' providers (chi web's
      # {url} body: the page's own).
      # @return [ContextAdded] the source's name
      # @raise [ContextProviders::Invalid] no bundle there resolves it
      def context_add_url(target, url, why:, hint:, added_by:, movable: nil)
        reply = request(:post, "#{session_path(target.session_id)}/context",
                        body: { url: url, why: why, hint: hint, added_by: added_by, movable: movable }.compact)
        if reply.status == 422 && no_provider?(reply)
          require_relative "../context_providers"
          detail = "no installed bundle on #{name} resolves #{url} (chi bundle install github-pr there for GitHub PRs)"
          raise ContextProviders::Invalid, detail
        elsif reply.status == 422
          require_relative "../context_providers"
          raise ContextProviders::Invalid, "#{reply.json["detail"]} (on #{name})"
        end
        context_added(reply)
        ContextAdded.new(name: reply.json.fetch("name"), movable_dropped: movable_dropped?(reply, movable))
      end

      # A movable flag sent that the 201 doesn't echo: an older chi web
      # dropped it.
      def movable_dropped?(reply, movable) = !movable.nil? && !reply.json.key?("movable")

      # @param fetched [ContextSources::Fetched]
      # @return [ContextPush]
      def context_push(target, name, fetched)
        ContextSources.check_name!(name)
        reply = request(:post, "#{session_path(target.session_id)}/context/#{name}/push",
                        body: { text: fetched.text, summary: fetched.summary, wake: fetched.wake, hint: fetched.hint })
        case reply.status
        when 200
          # An older chi web's answer names no wake: the line is as it was.
          wake = ContextPush::WAKES.find { |known| known.to_s == reply.json["wake"] }
          ContextPush.new(status: :pushed, before: reply.json["before"], revision: reply.json["revision"], wake: wake)
        when 404
          return ContextPush.new(status: :missing) if context_missing?(reply)

          raise_refusal(reply)
        when 409 then ContextPush.new(status: :not_push)
        when 410
          raise_refusal(reply) unless reply.error == "context_continued"

          ContextPush.new(status: :continued, next_id: reply.json["next_id"].to_s, in_flight: reply.json["in_flight"] == true)
        when 423 then reply.error == "context_busy" ? ContextPush.new(status: :busy) : raise_refusal(reply)
        when 400 then raise ContextSources::Invalid, reply.json["detail"].to_s
        else raise_refusal(reply)
        end
      end

      # @return [Array<ContextEntry>]
      def context_entries(target)
        reply = request(:get, "#{session_path(target.session_id)}/context", query: { full: 1 })
        raise_refusal(reply) unless reply.status == 200

        Array(reply.json["sources"]).map { |row| context_entry_of(row) }
      end

      # The session's candidates (chi web's list, ?full=1); none from a
      # chi web before them.
      # @return [Array<ContextCandidate>]
      def context_candidates(target)
        reply = request(:get, "#{session_path(target.session_id)}/context", query: { full: 1 })
        raise_refusal(reply) unless reply.status == 200

        Array(reply.json["candidates"]).filter_map do |row|
          next unless row.is_a?(Hash) && row["name"].is_a?(String)

          ContextCandidate.new(candidate: ContextSources::Candidate.from_h(row["name"], row), status: row["status"].to_s)
        end
      end

      # @return [ContextEntry, nil]
      def context_entry(target, name)
        ContextSources.check_name!(name)
        reply = request(:get, "#{session_path(target.session_id)}/context/#{name}", query: { full: 1 })
        return nil if context_missing?(reply)

        raise_refusal(reply) unless reply.status == 200

        context_entry_of(reply.json, text: reply.json["text"])
      end

      # @return [Symbol] :removed, :project or :missing
      def context_remove(target, name)
        ContextSources.check_name!(name)
        reply = request(:delete, "#{session_path(target.session_id)}/context/#{name}", query: { own: 1 })
        case reply.status
        when 200 then :removed
        when 409 then reply.error == "project_source" ? :project : raise_refusal(reply)
        when 404 then context_missing?(reply) ? :missing : raise_refusal(reply)
        else raise_refusal(reply)
        end
      end

      # --- a remote attach

      # The client a remote attached TUI talks to the session's worker
      # with, through this chi web.
      # @param worker [Hash] the live worker as POST …/wake or GET …/worker
      #   gave it: its epoch is its key (started_at for a worker from before
      #   the epoch in its sidecar)
      # @return [WebBridgeClient]
      def attach_client(id, worker:)
        require_relative "web_bridge_client"
        WebBridgeClient.new(remote: self, session_id: id, worker_key: worker["epoch"] || worker["started_at"])
      end

      # This chi web has +feature+ (GET /api/info's), else RemoteTooOld in
      # Remote.too_old_message's words.
      # @raise [RemoteFailed]
      def require_feature!(feature)
        check_server!
        raise RemoteTooOld, too_old(@version) unless Array(@features).include?(feature)
      end

      # POST …/wake: the session's live worker for a remote attach, started
      # when none runs, waited for up to +wait+ seconds there (a leaving
      # worker first: +read_timeout+ covers that wait too).
      # @return [WakeReply]
      # @raise [SessionManager::OwnedByTUI] a one-turn chi run has it there
      # @raise [Refused] a leftover scratch session (code scratch), or its
      #   Bridge didn't come in time (code worker_timeout): chi web's words,
      #   LaunchMode's constants
      # @raise [ArgumentError] no such session
      def attach_wake(id, wait:, read_timeout: nil)
        reply = request(:post, "#{session_path(id)}/wake", body: { wait: wait }, read_timeout: read_timeout)
        if reply.status != 200 && %w[scratch worker_timeout].include?(reply.error)
          raise Refused.new((reply.json["message"] || reply.json["detail"]).to_s, code: reply.error)
        end

        raise_refusal(reply) unless reply.status == 200

        json = reply.json
        WakeReply.new(woke: json["woke"] == true, worker: json["worker"], default_model: json["default_model"],
                      strategy: strategy_or_hard(json["parent_strategy"]), installed: json["installed"])
      end

      # GET …/worker: the session's worker now (never started).
      # @return [WorkerReply]
      # @raise [ArgumentError] no such session
      def attach_worker(id)
        reply = request(:get, "#{session_path(id)}/worker")
        raise_refusal(reply) unless reply.status == 200

        json = reply.json
        seconds = json["leave_seconds"]
        WorkerReply.new(live: json["live"] == true, stopped: json["stopped"] == true, worker: json["worker"],
                        strategy: strategy_or_hard(json["parent_strategy"]), default_model: json["default_model"],
                        leaving: json["leaving"] == true, leave_seconds: (seconds.to_f if seconds.is_a?(Numeric)))
      end

      # One request to a route, as the session commands make them (the
      # server check first; a refused token or a missing route raise
      # RemoteFailed): WebBridgeClient's, which maps the reply itself.
      # @return [HTTPTransport::Reply]
      # @raise [RemoteFailed]
      def route_request(method, path, **) = request(method, path, **)

      private

      def session_path(id) = "/api/sessions/#{id}"
      def monotonic = @clock.call

      def exists?(id)
        request(:get, session_path(id), query: { brief: 1 }).status == 200
      end

      # One request, after the first one's check that this chi web has the
      # routes (GET /api/info). A 401, a 403 forbidden, and a 404 for a
      # route it doesn't have (an older chi web) raise RemoteFailed here.
      def request(method, path, **)
        check_server!
        reply = @transport.call(method, path, **)
        refused = Remote.access_error(@entry, reply)
        raise refused if refused
        raise RemoteTooOld, too_old(@version) if missing_route?(reply)

        reply
      end

      def check_server!
        return if @checked

        reply = @transport.call(:get, "/api/info")
        if reply.json.is_a?(Hash)
          @version = reply.json["version"]
          @features = Array(reply.json["features"])
          @proxy = reply.json["proxy"]
        end
        problem = Remote.info_problem(@entry, reply)
        raise problem if problem

        @checked = true
      end

      def too_old(version) = Remote.too_old_message(@entry, version)

      # A grant asked bound to +identity+ came back bound to it, or is
      # revoked at once (its link never printed) and refused: belt and
      # braces behind BOUND_FEATURE.
      # @raise [RemoteFailed]
      def check_bound!(id, participant, identity)
        return if identity.nil? || participant.identity == identity.to_s.strip.downcase

        revoke_participants(id, participant: participant.id)
        raise RemoteFailed, "#{@entry.label}: its chi web issued #{participant.id} unbound, so chi revoked it: " \
                            "update chi there (chi update)"
      end

      def strategy_or_hard(json) = strategy_of(json) || Guardrails::ParentPolicy.strategy(Guardrails::ParentPolicy::HARD)

      # chi web's 404 for a path no route takes (#serve_static's), not a
      # route's own "no such session": its reason (Contract::NO_ROUTE), the
      # words for an older chi web's 404, which has none (a remote runs
      # another version).
      def missing_route?(reply)
        return false unless reply.status == 404 && reply.error == "not_found"

        reason = reply.json["reason"]
        return reason == Contract::NO_ROUTE unless reason.nil?

        reply.json["detail"].to_s.start_with?("not found: /")
      end

      def context_missing?(reply) = reply.status == 404 && reply.error == "context_missing"

      def no_provider?(reply) = reply.error == "no_provider"

      # chi web's 404 not_found detail for a missing session: "no session X" (Session::NotFound).
      SESSION_NOT_FOUND = /\Ano session (.+)\z/m

      # Session::NotFound for a missing session's 404, else an
      # ArgumentError with chi web's words (another route's 404). chi web
      # never answers Session::NONE_YET ("no session yet") as a 404
      # not_found; were it to, the pattern would read it as NotFound("yet").
      def not_found_error(detail)
        given = detail[SESSION_NOT_FOUND, 1]
        given ? Session::NotFound.new(given) : ArgumentError.new(detail)
      end

      # Raises what Local's callee raises for this refusal (chi web sends
      # the fields each class is built from; see docs/architecture.md, chi
      # web's routes for the session commands), else RemoteFailed.
      def raise_refusal(reply)
        json = reply.json.is_a?(Hash) ? reply.json : {}
        error = json["error"].to_s
        message = json["message"] || json["detail"]
        sid = json["session_id"]
        reason = json["reason"]&.to_sym
        case error
        when "not_found" then raise not_found_error(message.to_s)
        when "ambiguous_id" then raise Session::AmbiguousId.new(message, ids: Array(json["ids"]))
        when "owned_by_tui"
          raise SessionManager::ScratchSession, sid if json["scratch"] == true

          raise SessionManager::OwnedByTUI, sid
        when "worker_running", "still_stopping", "scheduled", "continuing", "delegate_unmovable", "chain_scheduled",
             "protection_unreadable", "transition_held"
          raise SessionManager::DeleteRefused.new(sid, reason || error.to_sym, message: message, ids: ids_of(json["ids"]),
                                                                               schedule_id: json["schedule_id"])
        when "tasks_running" then raise tasks_refusal(json, sid)
        when "context_busy" then raise ContextSources::Held, message.to_s
        when "busy", "scratch"
          raise SessionManager::ArchiveRefused.new(sid, reason, busy_id: json["busy_id"], message: (message if reason == :transition_held)) if reason
        when "continued", "open_children", "folder_gone", "transition_busy", "undo_pending"
          raise SessionContinue::Refused.new(sid, reason, ids: Array(json["ids"]),
                                                          detail: (message if %i[transition_busy undo_pending].include?(reason)))
        when "held", "not_running", "unsupported", "failed"
          if reason
            raise SessionManager::RestartRefused.new(sid, reason, version: json["version"], holds: json["holds"],
                                                     pid: json["pid"], via: invocation)
          end
        # worker_too_old, participants_not_installed, audience_not_served: an invite refused
        # there (ShareTerms), in its words.
        when "parent_answers_refused", "parent_continue_refused", "no_vision", ShareTerms::OLDER_WORKER,
             ShareTerms::NOT_INSTALLED, ShareTerms::AUDIENCE_NOT_SERVED
          raise Refused.new(message.to_s, code: error)
        # No model configured there, or --model's host unknown there: what spawn_session raises here (chi send: could not start a session).
        when "invalid_model" then raise ModelProfile::MissingModel, message.to_s
        when "stop_held" then raise SessionTransition::Busy.new(sid, kind: json["kind"]&.to_sym, successor_id: json["successor_id"], taker: :stop)
        # A toolkit whose config kit's groups: is invalid there: the same.
        when "toolkit_refused" then raise Toolkit::Refused, message.to_s
        # The grants store doesn't read there: chi share says what it says here.
        when "grants_unwritable" then raise Grants::Unwritable, message.to_s
        when /\Ainvalid_/, "missing_fields", "bad_images"
          # invalid_participant: chi share's name or ttl, an archived session
          raise BadRequest.new(message.to_s, code: error)
        end
        raise RemoteFailed, "#{@entry.label} answered #{reply.status}#{" #{error}" unless error.empty?}" \
                            "#{": #{message}" if message}"
      end

      # A 409 tasks_running as the refusal Local's callee raises, by its op;
      # the words are made here from the listing (one place for them).
      def tasks_refusal(json, sid)
        tasks = SessionManager::RunningTasks::Listing.from_wire(json["tasks"])
        # Whose worker was stopped (an older chi web sends only the Boolean).
        stopped = Session.valid_id?(json["stopped_worker"]) ? json["stopped_worker"] : json["worker_stopped"] == true
        if json["op"] == "archive"
          stopped_workers = Array(json["stopped_workers"]).select { |id| id.is_a?(String) && Session.valid_id?(id) }
          SessionManager::ArchiveRefused.new(sid, :tasks_running, tasks: tasks, worker_stopped: stopped,
                                                               sessions: json["sessions"], stopped_workers: stopped_workers)
        else
          SessionManager::DeleteRefused.new(sid, :tasks_running, tasks: tasks, worker_stopped: stopped,
                                                                 links: ids_of(json["links"]))
        end
      end

      def create_body(spec)
        body = { model: spec.model_name, client_id: spec.client_id, history: false }
        if spec.preview || spec.idle
          body.merge!(idle: true, preview: spec.preview)
        else
          body[:prompt] = spec.prompt
        end
        body[:check_vision] = true if spec.images
        if spec.continues
          body[:continues] = spec.continues
        else
          body[:dir] = spec.working_directory
          body.merge!(setup_body(spec.setup)) if spec.setup
          # An older chi web ignores it: no driver named.
          body[:driver] = spec.driver if spec.driver
        end
        body.compact
      end

      def setup_body(words)
        llm = words.llm_context&.to_h { |field, word| [LLM_CONTEXT_KEYS.fetch(field), word] }
        { llm_context: llm, thinking: words.thinking, toolkit: words.toolkit,
          tools: (words.tools unless Array(words.tools).empty?), no_tools: (words.no_tools unless Array(words.no_tools).empty?),
          settings: words.settings, parent_answers: words.parent_answers,
          bundles: (words.bundles unless words.bundles.empty?) }.compact
      end

      # SetupWords' llm_context fields as the create route names them
      # (LLMContextOverride::COMMAND_WORDS).
      LLM_CONTEXT_KEYS = { strategy: "strategy", apply: "apply", budget_tokens: "budget", cut: "cut" }.freeze
      private_constant :LLM_CONTEXT_KEYS

      def view_of(json, pending)
        owner = json["owner"] && OwnerLock::Owner.new(pid: nil, kind: json["owner"].to_s, started_at: nil)
        SessionView.new(id: json["id"], status: json["status"], title: json["title"],
                        display_title: json["display_title"] || json["title"] || json["first_preview"].to_s,
                        project_root: json["project_root"], project_id: json["project_id"],
                        working_directory: json["working_directory"],
                        model_name: json["model_name"], model_typed: json["model_typed"], model_alias: json["model_alias"],
                        parent_answers: json["parent_answers"], owner: owner,
                        pending_question: PendingQuestion.from_file(pending))
      end

      def wait_start_of(json)
        baseline = ReplyWait::Baseline.new(**(json["baseline"] || {}).transform_keys(&:to_sym))
        WaitStart.new(cursor: json["cursor"], baseline: baseline, own_turn: json["own_turn"], known_turn: json["known_turn"],
                      running: json["running"] == true, live: json["live"] == true, settled: json["settled"] == true,
                      last_turn_id: json["last_turn_id"])
      end

      RESULT_FIELDS = %i[text file outcome limit error_kind retryable cancel_reason stopped_by kept_steps turn_id origin
                         message_kept].freeze
      private_constant :RESULT_FIELDS

      def result_of(json)
        fields = RESULT_FIELDS.to_h { |key| [key, json[key.to_s]] }
        ReplyWait::Result.new(status: json["status"].to_s.to_sym, question: PendingQuestion.from_file(json["question"]),
                              **fields)
      end

      def strategy_of(json)
        return nil unless json.is_a?(Hash) && json["name"]

        Guardrails::ParentPolicy::Strategy.new(name: json["name"].to_s, allowed: Array(json["allowed"]).map(&:to_s).freeze,
                                               origin: (json["origin"] || "config").to_sym)
      end

      # chi web's answer/dismiss reply as the worker's Bridge would have
      # given it: 503 not_live is no worker (nil), 504 the Bridge's 408, 501
      # not_supported its 404 for a route it lacks, 409 question_not_pending
      # its 409, 502 bridge_secret its 403 (BridgeSecret); the rest as it came.
      def bridge_reply(reply)
        json = reply.json.is_a?(Hash) ? reply.json : {}
        case [reply.status, json["error"]]
        in [503, "not_live"] then nil
        in [404, "not_found"] then nil
        in [504, _] then BridgeClient::Response.new(status: 408, body: reply.body)
        in [501, "not_supported"] then BridgeClient::Response.new(status: 404, body: JSON.generate(json.merge("error" => "not_found")))
        in [502, BridgeSecret::ERROR] then BridgeClient::Response.new(status: 403, body: reply.body)
        else BridgeClient::Response.new(status: reply.status, body: reply.body)
        end
      end

      def context_added(reply)
        return if reply.status == 201

        case reply.error
        when "exists", "invalid_source", "invalid_json" then raise ContextSources::Invalid, reply.json["detail"].to_s
        else raise_refusal(reply)
        end
      end

      def context_entry_of(row, text: nil)
        source = ContextSources::Source.from_h(row["source"] || {})
        snapshot = ContextSources::Snapshot.from_h((row["snapshot"] || {}).merge("text" => text))
        ContextEntry.new(source: source, snapshot: snapshot, muted: row["muted"], shadowed: row["shadowed"],
                         unread: row["unread"])
      end

      def symbolize(value)
        case value
        when Hash then value.to_h { |key, item| [key.to_sym, symbolize(item)] }
        when Array then value.map { |item| symbolize(item) }
        else value
        end
      end
    end
  end
end
