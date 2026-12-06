# frozen_string_literal: true

require "cgi/escape" # CGI.escapeHTML; Ruby 4.0 ships only cgi/escape
require "digest"
require "fileutils"
require "json"
require "rubygems/version"
require "time"
require "uri"
require "rack"
require "rack/request"

require_relative "../analytics_file"
require_relative "../client_id"
require_relative "../degrade"
require_relative "../delivery"
require_relative "../answer_tail"
require_relative "../answer_refs"
require_relative "../question_asked"
require_relative "../project_init"
require_relative "../bridge_client"
require_relative "../worker_link"
require_relative "../bridge/bounded_queue"
require_relative "../bridge/card_store"
require_relative "../session"
require_relative "../session_manager"
require_relative "../session_metrics"
require_relative "../session_command_catalog"
require_relative "../steer"
require_relative "../host_registry"
require_relative "../effective_model"
require_relative "../llm_context_override"
require_relative "../working_set"
require_relative "../model_catalog"
require_relative "../model_profile"
require_relative "../session_setting"
require_relative "../thinking"
require_relative "../sampling_settings"
require_relative "../served_model"
require_relative "../project_scope"
require_relative "../prompt_history"
require_relative "../version"
require_relative "../config"
require_relative "../output_formatter"
require_relative "../image_store"
require_relative "../message_time"
require_relative "../context_candidates"
require_relative "../context_change"
require_relative "../context_note"
require_relative "../context_sources"
require_relative "../context_providers"
require_relative "../recap_store"
require_relative "../toolkit"
require_relative "../toolkit_suggest"
require_relative "../system_one/client"
require_relative "../turn_flow"
require_relative "../session_chain"
require_relative "../session_access"
require_relative "../parent_answers_command"
require_relative "../guardrails/parent_policy"
require_relative "markdown_renderer"
require_relative "token"
require_relative "capabilities"
require_relative "editor"
require_relative "../message_parts"
require_relative "../launch_mode"
require_relative "session_summary"
require_relative "session_hub"
require_relative "project_list"
require_relative "session_access_routes"
require_relative "principal"
require_relative "request_body"
require_relative "viewer"
require_relative "participant_access"
require_relative "participant_history"
require_relative "participant_images"
require_relative "participants_admin"
require_relative "participant_review"
require_relative "participant_show"
require_relative "message_display"
require_relative "plugin_chip_rows"
require_relative "session_show"
require_relative "session_create"
require_relative "ask_create"
require_relative "session_control"
require_relative "verify_fresh_routes"
require_relative "block_fix_routes"
require_relative "reload_check_route"
require_relative "working_set_routes"
require_relative "page_routes"
require_relative "push_routes"
require_relative "block_renderer_routes"
require_relative "update_check"
require_relative "update_ops"
require_relative "proxy_gate"
require_relative "../log"
require_relative "../paths"
require_relative "../redacted_inspect"
require_relative "../chi_home"
require_relative "../child_env"
require_relative "../installed_gem"
require_relative "../live_versions"

module Samagotchi
  module Web
    # Rack application that serves the Web UI and JSON API.
    #
    # This is the single-port control plane for Chi Web. It never constructs
    # an Engine directly — it talks to SessionManager over the file IPC layer.
    # Live SSE is proxied from each session's Bridge
    # (the single live client transport); history for any session — including
    # dead ones — is served by GET /api/sessions/:id/output from output/ files.
    class App
      # @lan holds the LAN access token.
      include RedactedInspect
      include RequestBody
      include SessionAccessRoutes
      include ParticipantAccess
      include ParticipantHistory
      include ParticipantImages
      include ParticipantsAdmin
      include ParticipantReview
      include ParticipantShow
      include MessageDisplay
      include PluginChipRows
      include SessionShow
      include SessionCreate
      include AskCreate
      include SessionControl
      include VerifyFreshRoutes
      include BlockFixRoutes
      include ReloadCheckRoute
      include WorkingSetRoutes
      include PageRoutes
      include PushRoutes
      include BlockRendererRoutes
      include ProxyGate

      DEFAULT_HOST = BridgeClient::HOST
      BRIDGE_WAIT_TIMEOUT = 10.0
      SESSION_ID_RE = /\A[0-9A-Za-z-]{1,64}\z/

      # GET /api/events: a `: ping` this often while idle, a queue this deep
      # per tab (an overflow ends the connection; the reconnect's snapshot
      # is the recovery), and the loop's longest wait before it looks at
      # whether the hub or the server is shutting down.
      EVENTS_HEARTBEAT = 15.0
      EVENTS_QUEUE = 256
      # Seconds GET /api/models waits for the hosts' lists before answering
      # with what it has (the listing goes on and fills the registry's cache).
      MODELS_WAIT_TIMEOUT = 4.0
      # The one refusal for an update operation (an install, a workers
      # restart, a chi web restart) asked while another one runs: 409 update_running.
      UPDATE_RUNNING = "a chi update operation is already running; try again when it ends"
      EVENTS_POLL = 1.0

      # A callable the event loops ask whether the server still runs;
      # Server.start points it at WEBrick's status once it has the server.
      attr_writer :server_running
      # The update operations the routes ask for (Server.start hands the same to AutoUpdate).
      attr_reader :update_ops

      # Set by Server.start: how chi web restarts itself (UpdateOps#restart_web=).
      def restart_web=(restarter)
        @update_ops.restart_web = restarter
      end

      # @param bridge_wait_timeout [Float] bounded seconds to wait for a
      #   freshly-spawned worker's bridge before answering POST /api/sessions.
      # @param working_set [Boolean] the stage view's working set
      #   (web.working_set); ?working_set=1|0 overrides it for one page load
      # @param stage_collapsed [Boolean] every session's stage starts folded
      #   to its status row (web.stage_collapsed: the page's default; a
      #   session folded by hand keeps its own, session_prefs.js)
      # @param reload_check [Boolean] the page checks each finished turn
      #   against a reload of it and posts the counts (web.reload_check,
      #   opt-in; POST /api/sessions/:id/reload_check logs them)
      # @param block_fix [String] "auto": the owner's page asks again for a
      #   block it couldn't draw in the newest answer (web.block_fix); "off": never
      # @param annotate_presets [String, Array] the quick replies next to
      #   Annotate (web.annotate_presets, "|"-separated); "" shows none. The
      #   page parses them (annotate_presets.js).
      # @param editor [String] what a ref opens on this machine (web.editor:
      #   a preset or a URL template, Web::Editor); only a local viewer gets
      #   it (#viewer_editor)
      # @param hub [SessionHub, nil] the session projection GET /api/sessions
      #   lists and GET /api/events streams from (Server always builds one);
      #   without one both routes answer 503
      # @param registry [HostRegistry, nil] the hosts GET /api/models lists
      #   (nil: built from config.yml's hosts:, again when they change)
      # @param models_wait_timeout [Float] bounded seconds GET /api/models
      #   waits for the hosts' lists
      # @param wait_poll_interval [Float] how often POST
      #   /api/sessions/:id/wait looks at the session (ReplyWait's poll)
      # @param lan [Hash, nil] LAN mode (web.host: lan): { ip:, token: },
      #   the address the server also listens on and its access token (a
      #   String, or a Web::Token::Source that follows the file); nil:
      #   loopback only, no token
      # @param grants [Grants, nil] the participants' grants (default: the
      #   store next to +state_dir+, Grants.path)
      # @param public_url [PublicUrl, nil] behind an auth proxy
      #   (web.public_url, ProxyGate): every request needs a token
      # @param public_token [String, Token::Source, nil] the access token
      #   with +public_url+ (the LAN one when both are set)
      # @param push [Push::Runtime, nil] Web Push for this run (PushRoutes);
      #   nil: off (no https public_url, or web.push.enabled false)
      # @param start_dir [String] the folder chi web starts in (StartDir):
      #   where a new session without a dir starts (nil: the cwd)
      # @param update_ops [UpdateOps, nil] the update operations (nil: built
      #   from +update_runner+ and +update_blocked+, the specs' seams)
      def initialize(manager: nil, session_class: nil, state_dir: nil, public_dir: nil,
                     bridge_wait_timeout: BRIDGE_WAIT_TIMEOUT, markdown: false, hub: nil,
                     annotate_presets: Config::BY_KEY["web.annotate_presets"].default,
                     editor: Config::BY_KEY["web.editor"].default,
                     events_heartbeat: EVENTS_HEARTBEAT, events_queue: EVENTS_QUEUE,
                     registry: nil, models_wait_timeout: MODELS_WAIT_TIMEOUT, lan: nil,
                     working_set: Config::BY_KEY["web.working_set"].default, wait_poll_interval: ReplyWait::POLL_INTERVAL,
                     reload_check: Config::BY_KEY["web.reload_check"].default,
                     block_fix: Config::BY_KEY["web.block_fix"].default,
                     stage_collapsed: Config::BY_KEY["web.stage_collapsed"].default,
                     grants: nil, public_url: nil, public_token: nil, push: nil, start_dir: nil, update_runner: nil,
                     update_blocked: nil, update_ops: nil)
        @start_dir = start_dir
        @manager = manager || SessionManager
        @registry = registry
        @registry_given = !registry.nil?
        @models_wait_timeout = models_wait_timeout
        @models_mutex = Mutex.new
        @models_thread = nil
        @session_class = session_class || Session
        @state_dir = state_dir
        @public_dir = public_dir || File.expand_path("public", __dir__)
        @bridge_wait_timeout = bridge_wait_timeout
        @markdown_renderer = MarkdownRenderer.new(enabled: markdown)
        @working_set = working_set
        @reload_check = reload_check
        @block_fix = block_fix.to_s
        @stage_collapsed = stage_collapsed
        @reload_checks = ReloadCheckRoute::Seen.new
        @annotate_presets = annotate_presets.is_a?(Array) ? annotate_presets.join("|") : annotate_presets.to_s
        @editor_url = Editor.template(editor)
        @hub = hub
        @events_heartbeat = events_heartbeat
        @events_queue = events_queue
        @server_running = -> { true }
        @lan = lan
        @refused_mutex = Mutex.new
        @refused_logged = {}
        @wait_poll_interval = wait_poll_interval
        @push = push
        @update_ops = update_ops || UpdateOps.new(hub: hub, manager: @manager, state_dir: state_dir,
                                                  runner: update_runner, blocked: update_blocked)
        init_participant_access(grants, state_dir)
        init_participant_images
        init_proxy_gate(public_url, public_token)
      end

      def call(env)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        response = unframed(route(env))
        log_request(env, response, started)
        response
      end

      private

      # No page of chi web's may be framed by another (clickjacking): every
      # HTML answer says so. frame-src 'none': a page's own frames can't navigate
      # anywhere, which a block renderer's frame's own CSP doesn't stop (a srcdoc
      # frame still loads under it; docs/internals/block-renderers.md). The page's
      # full CSP is a later change.
      FRAME_HEADERS = { "X-Frame-Options" => "DENY", "Content-Security-Policy" => "frame-ancestors 'none'; frame-src 'none'" }.freeze
      FRAME_DESTS = %w[iframe frame embed object].freeze

      def unframed(response)
        status, headers, body = response
        return response unless headers["Content-Type"].to_s.start_with?("text/html")

        [status, headers.merge(FRAME_HEADERS), body]
      end

      # A frame/embed/object load from anything but the page's own origin.
      def framed?(env)
        FRAME_DESTS.include?(env["HTTP_SEC_FETCH_DEST"].to_s.downcase) &&
          env["HTTP_SEC_FETCH_SITE"].to_s.downcase != "same-origin"
      end

      # The routes, first match wins: a handler takes the request and the
      # path's captures (the session id, an image's name). The fourth column
      # is the action the route performs (a Web::Privileges name, checked
      # by the request's Principal#permits? against its role, Web::Roles);
      # a row a participant's role reaches has its handler answer them as
      # theirs (the participant page, the trimmed info, the filtered show;
      # docs/internals/participants.md). A :session route runs in
      # #session_route: an ArgumentError is its unknown session.
      ROUTES = [
        ["GET", %r{\A/(?:index\.html)?\z}, :serve_index, :view_session],
        ["GET", %r{\A/api/sessions\z}, :handle_list, :sessions],
        ["GET", %r{\A/api/projects\z}, :handle_projects, :sessions],
        ["POST", %r{\A/api/projects\z}, :handle_project_create, :sessions],
        ["POST", %r{\A/api/sessions\z}, :handle_create, :sessions],
        ["GET", %r{\A/api/sessions/resolve\z}, :handle_resolve, :view_session],
        ["GET", %r{\A/api/sessions/summaries\z}, :handle_summaries, :sessions],
        ["GET", %r{\A/api/info\z}, :handle_info, :view_session],
        ["POST", %r{\A/api/token\z}, :handle_token, :view_session],
        ["GET", %r{\A/api/models\z}, :handle_models, :models], *PageRoutes::ROUTES,
        ["GET", %r{\A/api/history\z}, :handle_history, :prompt_history],
        ["GET", %r{\A/api/events\z}, :handle_events, :sessions],
        ["POST", %r{\A/api/update\z}, :handle_update, :update],
        ["POST", %r{\A/api/update/restart_workers\z}, :handle_restart_workers, :update],
        ["POST", %r{\A/api/update/restart_web\z}, :handle_restart_web, :update],
        ["POST", %r{\A/api/render\z}, :handle_render, :render], *McpRoute::ROUTES,
        ["GET", %r{\A/api/sessions/([^/]+)/stream\z}, :handle_stream, :view_session],
        ["GET", %r{\A/api/sessions/([^/]+)/output\z}, :handle_output, :inspect_session, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/cancel\z}, :handle_cancel, :stop_own_turn, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/tasks/([^/]+)/stop\z}, :handle_task_stop, :session_controls, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/turn/([^/]+)/dequeue\z}, :handle_dequeue_turn, :stop_own_turn, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/stop\z}, :handle_stop, :session_controls, :session],
        ["GET", %r{\A/api/sessions/([^/]+)/holds\z}, :handle_session_holds, :session_controls, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/holds/stop\z}, :handle_stop_holds, :session_controls, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/restart\z}, :handle_restart, :session_controls, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/archive\z}, :handle_archive, :session_controls, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/unarchive\z}, :handle_unarchive, :session_controls, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/turn\z}, :handle_turn, :send, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/wait/prepare\z}, :handle_wait_prepare, :send, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/wait\z}, :handle_wait, :send, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/ask\z}, :handle_ask, :ask, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/verdicts/([^/]+)/fresh\z}, :handle_verify_fresh, :send, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/blocks/fix\z}, :handle_block_fix, :block_renderers, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/notes\z}, :handle_notes, :context, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/wake\z}, :handle_wake, :session_controls, :session],
        ["GET", %r{\A/api/sessions/([^/]+)/worker\z}, :handle_worker, :session_controls, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/exit\z}, :handle_exit, :session_controls, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/recap\z}, :handle_recap, :session_controls, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/reload_check\z}, :handle_reload_check, :session_controls, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/guardrails/wrong\z}, :handle_system_one_wrong, :answer_cards, :session],
        ["GET", %r{\A/api/sessions/([^/]+)/stats\z}, :handle_stats, :inspect_session, :session],
        ["GET", %r{\A/api/sessions/([^/]+)/children/counts\z}, :handle_children_counts, :sessions, :session],
        ["GET", %r{\A/api/sessions/([^/]+)/turns/([^/]+)/records\z}, :handle_turn_records, :inspect_session, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/answer\z}, :handle_question_answer, :answer_cards],
        ["POST", %r{\A/api/sessions/([^/]+)/question/dismiss\z}, :handle_question_dismiss, :answer_cards],
        ["POST", %r{\A/api/sessions/([^/]+)/command\z}, :handle_command, :session_controls, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/images\z}, :handle_image_upload, :images, :session],
        ["GET", %r{\A/api/sessions/([^/]+)/images/([^/]+)\z}, :handle_image, :images, :session],
        ["GET", %r{\A/api/sessions/([^/]+)/context\z}, :handle_context_list, :context, :session],
        *PeerRoutes::ROUTES,
        ["GET", %r{\A/api/sessions/([^/]+)/context/([^/]+)\z}, :handle_context_show, :context, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/context\z}, :handle_context_add, :context, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/context/([^/]+)/push\z}, :handle_context_push, :context, :session],
        ["DELETE", %r{\A/api/sessions/([^/]+)/context/([^/]+)\z}, :handle_context_delete, :context, :session],
        *WorkingSetRoutes::ROUTES,
        ["GET", %r{\A/api/sessions/([^/]+)/prompt_history\z}, :handle_prompt_history, :own_prompt_history, :session],
        ["GET", %r{\A/api/sessions/([^/]+)/participants\z}, :handle_participants_list, :participants_admin, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/participants\z}, :handle_participants_invite, :participants_admin, :session],
        ["DELETE", %r{\A/api/sessions/([^/]+)/participants\z}, :handle_participants_revoke, :participants_admin, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/participants/([^/]+)/cap\z}, :handle_participants_cap, :participants_admin, :session],
        ["GET", %r{\A/api/participants\z}, :handle_participants_list, :participants_admin],
        ["DELETE", %r{\A/api/participants\z}, :handle_participants_revoke, :participants_admin],
        ["GET", %r{\A/api/push\z}, :handle_push_info, :push],
        ["POST", %r{\A/api/push/subscriptions\z}, :handle_push_subscribe, :push],
        ["DELETE", %r{\A/api/push/subscriptions\z}, :handle_push_unsubscribe, :push],
        # The id checked in the handler (participant_gate_spec fills ([^/]+) captures only).
        ["PATCH", %r{\A/api/push/subscriptions/([^/]+)\z}, :handle_push_prefs, :push],
        ["DELETE", %r{\A/api/push/subscriptions/([^/]+)\z}, :handle_push_remove, :push],
        ["POST", %r{\A/api/push/test\z}, :handle_push_test, :push],
        ["POST", %r{\A/api/push/presence\z}, :handle_push_presence, :push],
        ["GET", %r{\A/api/block_renderers\z}, :handle_block_renderers, :block_renderers],
        ["GET", %r{\A/api/block_renderers/([^/]+)/([^/]+)\z}, :handle_block_renderer_file, :block_renderers],
        # Before the plain /api/sessions/:id rows; query-only (force).
        ["DELETE", %r{\A/api/sessions/([^/]+)/chain\z}, :handle_delete_chain, :session_controls, :session],
        ["GET", %r{\A/api/sessions/([^/]+)/delete_plan\z}, :handle_delete_plan, :session_controls, :session],
        ["GET", %r{\A/api/sessions/([^/]+)\z}, :handle_show, :view_session, :session],
        ["DELETE", %r{\A/api/sessions/([^/]+)\z}, :handle_delete, :session_controls, :session]
      ].freeze

      def route(env)
        req = Rack::Request.new(env)
        return forbidden unless local_host_header?(env)
        return cross_origin if cross_site?(env)
        return error_response(403, "framed", "chi web's pages can't be framed by another page") if framed?(env)
        # The fragment trade's script, which the 401 page loads: no secret in it.
        return serve_static(req) if req.get? && GATE_FREE_PATHS.include?(req.path_info)
        return probe_info if probe_info?(req)

        principal, denied = token_gate(req)
        return denied if denied

        # The principal the handlers read (#principal): never the body's.
        env[PRINCIPAL_ENV] = principal
        participant_seen(req, principal) unless principal.owner?
        ROUTES.each do |verb, pattern, handler, action, kind|
          next unless req.request_method == verb && (m = pattern.match(req.path_info))
          # Before the permission: a participant learns nothing of another session.
          return unknown_session(m.captures.first) if other_session?(principal, req.path_info, m.captures)
          return not_permitted_for(req, principal) unless principal.permits?(action)

          # Every /api/sessions/:id route: an id that isn't one (Session.valid_id?,
          # "..", a %2F) is an unknown session before any handler makes a path.
          # (/api/sessions/resolve and /summaries take no id.)
          if req.path_info.start_with?("/api/sessions/") && !m.captures.empty? && !Session.valid_id?(m.captures.first)
            return session_not_found(m.captures.first)
          end

          return session_route(principal, m.captures.first) { send(handler, req, *m.captures) } if kind == :session

          return send(handler, req, *m.captures)
        end
        # Anything else is a file under public_dir (/assets/*, /public/* or
        # a bare path such as /style.css), or 404.
        serve_static(req)
      rescue Toolkit::Refused => e
        # A new session (create, continue, fork, review) on a config kit
        # with an invalid groups: (Toolkit.check_new!), whichever handler
        # spawned it.
        error_response(400, "toolkit_refused", e.message)
      rescue BodyTooLarge => e
        # Connection: close, so Web::Server ends the connection rather than
        # read the rest of the body to keep it alive.
        status, headers, body = error_response(413, "too_large", e.message)
        [status, headers.merge("Connection" => "close"), body]
      rescue StandardError => e
        Log.exception(:web, "request_failed", e, method: env["REQUEST_METHOD"], path: env["PATH_INFO"])
        # A participant never reads an exception's words (they may name a
        # host path): the log has them.
        error_response(500, "internal_error", owner_env?(env) ? e.message : "chi web failed on this request")
      end

      # Whether the request's principal is the owner (none yet: the gate
      # didn't pass, so not a participant either).
      def owner_env?(env) = env[PRINCIPAL_ENV].nil? || env[PRINCIPAL_ENV].owner?

      # A :session route's handler: the ArgumentError its session lookup
      # raises (Session.load, the manager's find) is a 404 not_found with
      # its message. Only these routes: elsewhere an ArgumentError is a bug,
      # #route's 500. A handler's own rescues run first.
      def session_route(principal = nil, id = nil)
        yield
      rescue ArgumentError => e
        return error_response(404, "not_found", e.message) if principal.nil? || principal.owner?

        # A participant's 404 never carries a lookup's words (a path): it
        # names their own session's id (valid_id? passed), nothing else.
        session_not_found(id)
      end

      # API requests at debug level (not the page and its assets): method,
      # path, status, time. Never a body or the query; only a tail=1 read
      # (the page's end-of-turn re-read) and a timing=1 one (its fallback
      # when the merge came up short) are marked, to tell them from a full one.
      def log_request(env, response, started)
        path = env["PATH_INFO"].to_s
        return unless path.start_with?("/api/") && Log.level?(:debug)

        params = env["QUERY_STRING"].to_s.split("&")
        marks = {}
        marks[:tail] = true if params.include?("tail=1")
        marks[:timing] = true if params.include?("timing=1")
        Log.debug(:web, "request", sid: path[%r{\A/api/sessions/([^/]+)}, 1], method: env["REQUEST_METHOD"], path: path,
                                   status: response[0], **marks,
                                   ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round)
      end

      # The payload's capabilities (Capabilities, per request) and, next to
      # them, editor_url: the URL template a ref opens (web.editor), nil
      # when this viewer can't open one.
      def viewer_capabilities(req)
        editor_url = @editor_url && local_viewer?(req) ? @editor_url : nil
        { capabilities: Capabilities.for(@markdown_renderer, editor: !editor_url.nil?).to_h, editor_url: editor_url }
      end

      # A viewer on this machine, whose editor can open the session's
      # paths: a loopback peer, or this Mac on its own LAN address (the LAN
      # URL or its QR code opened here). The phone isn't. An SSH tunnel or
      # a local reverse proxy looks like loopback too (a known gap), unless
      # it leaves a trace and web.public_url is set (#proxied?).
      def local_viewer?(req)
        return false if proxied?(req)

        peer = req.get_header("REMOTE_ADDR").to_s
        LOOPBACK_PEERS.include?(peer) || (!@lan.nil? && peer == @lan[:ip])
      end

      LOOPBACK_NAMES = %w[127.0.0.1 [::1] localhost].freeze
      LOOPBACK_PEERS = %w[127.0.0.1 ::1 ::ffff:127.0.0.1].freeze

      # Only 127.0.0.1 / [::1] / localhost (any port), and in LAN mode the
      # LAN address, are answered. The socket is bound to those, but a Host
      # check stops DNS-rebinding pages. It reads the raw Host header:
      # Rack's req.host trusts X-Forwarded-Host, which such a page could
      # set. A request with no Host (HTTP/1.0) is answered only for a
      # loopback peer. With web.public_url its host (with its port, exactly)
      # is answered too.
      def local_host_header?(env)
        host = env["HTTP_HOST"].to_s
        return LOOPBACK_PEERS.include?(env["REMOTE_ADDR"].to_s) if host.empty?
        return true if @public_url&.host?(host)

        name = host.downcase.sub(/:\d*\z/, "")
        LOOPBACK_NAMES.include?(name) || (!@lan.nil? && name == @lan[:ip])
      end

      TOKEN_COOKIE = "chi_token"
      # The owner's cookie holds the token, but on the LAN a loopback
      # peer's holds Token.loopback_cookie (#owner_cookie_value): a cookie
      # for 127.0.0.1 goes to every server on any of its ports (a dev
      # server that logs headers), and that value works nowhere else.
      # 400 days, the longest a browser keeps a cookie (Chrome's cap). No
      # Secure: the LAN page is plain http. Lax, not Strict: a token link
      # opened from another site (a web messenger) makes its 303 chain
      # cross-site, and a Strict cookie wouldn't ride on the redirected GET;
      # the cross-site check already refuses what Strict would add.
      TOKEN_COOKIE_ATTRIBUTES = "HttpOnly; SameSite=Lax; Path=/; Max-Age=34560000"
      REFUSED_LOG_INTERVAL = 60.0
      REFUSED_LOG_KEYS = 256

      # Where #route keeps the request's Principal for its handlers.
      PRINCIPAL_ENV = "samagotchi.principal"
      PAGE_PATHS = ["/", "/index.html"].freeze
      # POST {code} or {token}: the page trades a link's one-time code (its
      # #code= fragment, token_fragment.js) or a pasted token (the 401 page's
      # form) for the cookie.
      TOKEN_TRADE_PATH = "/api/token"
      TRADE_BODY_LIMIT = 4096
      # Exact paths served before the token gate (still after the Host,
      # cross-site and frame checks), none holding a secret: the 401 page's
      # fragment trade script, and what a Home Screen app fetches without
      # the cookie (Chrome fetches a manifest without credentials): the
      # manifest, the service worker and the icons (Web Push).
      GATE_FREE_PATHS = ["/token_fragment.js", "/manifest.webmanifest", "/sw.js", "/apple-touch-icon.png",
                         "/icons/chi-180.png", "/icons/chi-192.png", "/icons/chi-512.png"].freeze

      # The request's Principal, as #route resolved it.
      def principal(req) = req.env.fetch(PRINCIPAL_ENV)

      # LAN mode: every route needs the access token, from a phone and from
      # this machine's loopback too (a pair participant's shell runs here),
      # as the chi_token cookie or an Authorization: Bearer header; only
      # GATE_FREE_PATHS and chi's token-less /api/info probe
      # (ProxyGate#probe_info?) are answered without it. The page with
      # ?token= (or a link's #code=, POST /api/token) trades it for the
      # cookie and a 303 to itself without it, so the token doesn't stay in
      # the browser's history.
      # @return [Array(Principal, nil), Array(nil, Array)] the request's
      #   principal (#principal_for), or the response that refuses it
      def token_gate(req)
        principal = principal_for(req)
        return [nil, refused_token(req)] if principal.nil?

        # The cookie gets the participant's grant's token, or the owner's
        # cookie value (the loopback one on the LAN's 127.0.0.1).
        if token_trade?(req)
          token = req.env[GRANT_TOKEN_ENV] || owner_cookie_value(req)
          return [nil, token_redirect(req, token)] unless fragment_trade?(req)
          return [nil, form_trade_redirect(req, token)] if form_post?(req)

          return [nil, token_cookie_response(req, token)]
        end

        [principal, nil]
      end

      # Who the request is, from the token it presents (the page's ?token=
      # on a trade, else the Bearer header or the cookie): the owner for
      # the access token; a participant for a live grant's token (a chp_
      # one, looked up only when no owner token was given), wherever the
      # request comes from, this machine's loopback too; with neither, the
      # owner only on a chi web that asks no token (loopback only: no LAN
      # mode, no web.public_url), else nil. The owner's cookie on the LAN's
      # loopback is the loopback value (#loopback_cookie: it stands for the
      # token in +given+). An ended or unknown grant's
      # token is nil anywhere: it never falls back to the owner.
      # @return [Principal, nil]
      # With web.public_url (ProxyGate) every request needs a token, and a
      # proxied one is #proxied_principal's.
      def principal_for(req)
        given = presented_tokens(req)
        return proxied_principal(req, given) if proxied?(req)
        return Principal::OWNER if (@lan || @public_url) && owner_token?(given)

        grant_tokens = given.select { |value| Grants.token?(value) }
        return Principal::OWNER if grant_tokens.empty? && !token_required?(req)

        participant_principal(req, grant_tokens)
      end

      # With web.public_url a request from this machine that didn't come
      # through the proxy (curl, chi's own callers) presents the Bearer
      # header only: no cookie, and no trade that would set one. A cookie for
      # 127.0.0.1 goes to every server on any of its ports. A LAN peer
      # (web.host lan) keeps the LAN's token link and cookie; a loopback
      # peer of a LAN chi web reads its cookie through #loopback_cookie.
      def presented_tokens(req)
        return [traded_token(req)] if token_trade?(req)
        return [bearer_token(req)] if direct_public?(req)

        cookie = req.cookies[token_cookie_name(req)]
        [bearer_token(req), loopback_cookie_peer?(req) ? loopback_cookie(cookie) : cookie]
      end

      # A loopback peer of a LAN chi web, whose owner cookie holds the
      # loopback value. With web.public_url, #direct_public? takes the
      # Bearer only. A request with a proxy's trace (one the user forwards
      # to loopback by hand) is the LAN's: a leaked loopback value must not
      # work from off this machine through it.
      def loopback_cookie_peer?(req)
        !@lan.nil? && @public_url.nil? && LOOPBACK_PEERS.include?(req.get_header("REMOTE_ADDR").to_s) &&
          !proxy_trace?(req.env)
      end

      # What a trade sets as the owner's cookie.
      def owner_cookie_value(req)
        loopback_cookie_peer?(req) ? Token.loopback_cookie(current_token) : current_token
      end

      # A loopback peer's cookie: the loopback value stands for the owner's
      # token, a grant's chp_ token is itself, and anything else, the token
      # itself included (a 0.130.0 cookie, #refused_token clears it), is
      # nothing.
      def loopback_cookie(value)
        return current_token if token_match?(value, Token.loopback_cookie(current_token))

        Grants.token?(value) ? value : nil
      end

      def direct_public?(req)
        !@public_url.nil? && LOOPBACK_PEERS.include?(req.get_header("REMOTE_ADDR").to_s) && !proxied?(req)
      end

      # The token a trade presents: the page's ?token=, or POST /api/token's
      # body's (read once): its token, or the token a one-time link code
      # stands for (LinkCodes#redeem: used up here, whatever the gate says,
      # but for a grant's code bound to another identity: decision C, kept
      # for the right one, and refused token_bound, #code_token).
      def traded_token(req)
        # The page's trade is the query string's only: req.params would
        # parse a urlencoded or multipart body too, before the gate.
        return req.GET["token"] unless fragment_trade?(req)

        req.env.fetch(TRADED_TOKEN_ENV) do
          value = begin
            # Under TRADE_BODY_LIMIT: a body of the limit or more is no token.
            raw = request_body(req, TRADE_BODY_LIMIT - 1)
            form_post?(req) ? Rack::Utils.parse_query(raw) : parse_json(raw)
          rescue BodyTooLarge
            nil
          end
          value = {} unless value.is_a?(Hash)
          req.env[TRADED_TOKEN_ENV] = value.key?("code") ? code_token(req, value["code"]) : string_or_nil(value["token"])
        end
      end

      def string_or_nil(value) = value.is_a?(String) ? value : nil

      # A bound grant's code is checked before it is used up: presented by
      # another identity, or not through the proxy, it stays (the one it was
      # sent to can still open it) and the trade is refused token_bound.
      def code_token(req, code)
        kind, token = @link_codes.redeem(code) do |found_kind, found_token|
          found_kind == :owner || code_identity_ok?(req, found_token)
        end
        kind == :owner ? current_token : token
      end

      def code_identity_ok?(req, token)
        grant = @grants.lookup(token)
        # No grant to check it against (deleted, left out of a newer store,
        # a store that doesn't read): kept, the trade refused.
        return false if grant.nil?
        return true unless grant.identity

        proxied = proxied?(req)
        state, identity = proxied ? proxy_identity(req) : [:none, nil]
        identity = nil unless state == :ok
        return true if bound_ok?(grant, identity, proxied)

        refuse_bound(req, grant, identity)
        false
      end

      TRADED_TOKEN_ENV = "samagotchi.traded_token"

      def fragment_trade?(req) = req.post? && req.path_info == TOKEN_TRADE_PATH

      # The 401 page's paste box, posted as a form (no script needed).
      def form_post?(req) = req.media_type == "application/x-www-form-urlencoded"

      def owner_token?(given) = given.any? { |value| token_match?(value, current_token) }

      # The cookie a request's token rides in, its name and attributes per
      # request: a proxied request's is ProxyGate::SECURE_COOKIE, Secure (the
      # public URL is https). A browser may hold both.
      def token_cookie_name(req) = proxied?(req) ? SECURE_COOKIE : TOKEN_COOKIE

      def token_cookie_attributes(req)
        proxied?(req) ? "Secure; #{TOKEN_COOKIE_ATTRIBUTES}" : TOKEN_COOKIE_ATTRIBUTES
      end

      def token_cookie(req, value)
        "#{token_cookie_name(req)}=#{value}; #{token_cookie_attributes(req)}"
      end

      def cleared_token_cookie(req)
        "#{token_cookie_name(req)}=; #{token_cookie_attributes(req).sub(/Max-Age=\d+/, "Max-Age=0")}"
      end

      # Whether the gate asks this request for a token: on a chi web on the
      # LAN or behind a proxy, every request does, this machine's loopback
      # too. Only a loopback-only chi web takes loopback as the owner.
      def token_required?(_req) = !(@public_url || @lan).nil?

      # The page opened with ?token= (a gated request, or a grant's token
      # anywhere): its token is traded for the cookie, whatever else the
      # request carries.
      # POST /api/token is the same trade for a token the page found in its
      # URL's fragment.
      def token_trade?(req)
        return false if direct_public?(req)

        # Through the proxy no GET trade (a ?token= rides the sign-in
        # redirect, and a crafted link would swap the owner's cookie): a
        # link's #code= and the 401 page's POST do it.
        page = req.get? && PAGE_PATHS.include?(req.path_info) && req.GET.key?("token") && !(@public_url && proxied?(req))
        return false unless page || fragment_trade?(req)

        token_required?(req) || Grants.token?(traded_token(req))
      end

      # The 401 for a request #principal_for refused: an ended grant's, else
      # unauthorized. On a peer the gate doesn't ask, a grant's cookie that
      # no longer works is cleared too, so the browser it was left in (the
      # owner's, who opened a participant link) is the owner's again. A
      # LAN chi web's loopback peer whose cookie is the token itself (set
      # before the loopback value) has it cleared, so it stops riding to
      # the other local ports.
      def refused_token(req)
        response = grant_bound_response(req) || grant_ended_response(req) || unauthorized(req)
        cookie = req.cookies[token_cookie_name(req)]
        stale = loopback_cookie_peer?(req) && token_match?(cookie, current_token)
        return response unless stale || (!token_required?(req) && Grants.token?(cookie))

        status, headers, body = response
        [status, headers.merge("Set-Cookie" => cleared_token_cookie(req)), body]
      end

      def bearer_token(req) = req.get_header("HTTP_AUTHORIZATION").to_s[/\ABearer +(\S+)\z/, 1]

      def current_token
        token = @lan ? @lan[:token] : @public_token
        token.respond_to?(:current) ? token.current : token
      end

      def token_match?(given, token)
        return false if given.nil? || given.empty? || token.nil? || token.empty?

        Rack::Utils.secure_compare(given, token)
      end

      # The same page (and its other parameters, as they were written), the
      # token traded for the cookie. Proxied, the Location is absolute from
      # web.public_url: WEBrick would make a relative one absolute from the
      # first X-Forwarded-Host/-Proto, which a client sets through
      # oauth2-proxy (an open redirect).
      def token_redirect(req, token)
        query = req.query_string.split("&").reject { |pair| pair.split("=", 2).first == "token" }.join("&")
        location = query.empty? ? req.path_info : "#{req.path_info}?#{query}"
        location = "#{@public_url.origin}#{location}" if proxied?(req)
        [303, { "Location" => location, "Set-Cookie" => token_cookie(req, token),
                "Cache-Control" => "no-store", "Content-Length" => "0" }, []]
      end

      # The paste box's trade: the cookie and a 303 to the page (absolute
      # from web.public_url when proxied, as #token_redirect).
      def form_trade_redirect(req, token)
        location = proxied?(req) ? "#{@public_url.origin}/" : "/"
        [303, { "Location" => location, "Set-Cookie" => token_cookie(req, token), "Cache-Control" => "no-store",
                "Content-Length" => "0" }, []]
      end

      # The fragment trade's answer: the cookie, no body.
      def token_cookie_response(req, token)
        [204, { "Set-Cookie" => token_cookie(req, token), "Cache-Control" => "no-store" }, []]
      end

      # POST /api/token past the gate without a trade (nothing to trade here:
      # no token is asked of this request): nothing to do.
      def handle_token(_req) = [204, { "Cache-Control" => "no-store" }, []]

      def handle_update(req)
        return error_response(503, "no_hub", "this chi web has no session hub") unless @hub

        payload = parse_json(request_body(req, 16_384, what: "an update request"))
        return error_response(400, "invalid_update", "expected a JSON object with a version") unless payload.is_a?(Hash)

        version = payload["version"]
        # Gem::Version.correct? lets surrounding whitespace through; argv gets none.
        unless version.is_a?(String) && !version.match?(/\s/) && Gem::Version.correct?(version)
          return error_response(400, "invalid_version", "version must be a gem version")
        end

        version = Gem::Version.new(version).to_s
        if Gem::Version.new(version) <= Gem::Version.new(VERSION)
          return error_response(409, "update_not_newer", "version #{version} is not newer than this chi")
        end

        # Found out here, not from the hub: UpdateCheck (off with update.notify: off) is what tells it.
        blocked = @update_ops.blocked_reason
        return json_response(409, { error: "update_blocked", reason: blocked }) if blocked

        case @update_ops.install(version)
        when :busy then error_response(409, "update_running", UPDATE_RUNNING)
        when :start_failed then error_response(503, "update_start_failed", "couldn't start chi update")
        else json_response(202, { state: "running", version: version })
        end
      end

      def handle_restart_workers(_req)
        return error_response(503, "no_hub", "this chi web has no session hub") unless @hub

        case @update_ops.restart_workers
        when :busy then error_response(409, "update_running", UPDATE_RUNNING)
        when :start_failed then error_response(503, "restart_start_failed", "couldn't start worker restarts")
        else json_response(202, { state: "running" })
        end
      end

      def handle_restart_web(_req)
        case @update_ops.restart_web
        when :unavailable then error_response(503, "restart_unavailable", "chi web cannot restart itself in this process")
        when :busy then error_response(409, "update_running", UPDATE_RUNNING)
        when :started then json_response(202, { state: "restarting" })
        when :start_failed then error_response(503, "restart_start_failed", "couldn't start chi web's restart")
        when :no_wrapper
          error_response(409, "restart_unavailable", "no chi wrapper to restart into (installed with --bindir?); " \
                                                     "restart chi web in its terminal")
        else error_response(409, "restart_requested", "chi web is already restarting")
        end
      end

      def unauthorized(req)
        reason = req.env[REFUSED_ENV]
        log_refused(refused_peer(req), req.path_info, reason)
        return api_unauthorized(req, unauthorized_detail(req, reason)) if req.path_info.start_with?("/api/")

        body = unauthorized_page(req)
        [401, { "Content-Type" => "text/html; charset=utf-8", "Content-Length" => body.bytesize.to_s, "Cache-Control" => "no-store" },
         [body]]
      end

      # Which page a refused page request gets: the LAN page with no
      # web.public_url, the proxy page for a request that came through it,
      # and for a browser on this machine the one pointing at the public
      # address (#direct_public?): there the paste box can't help.
      def unauthorized_page(req)
        return direct_public_page if direct_public?(req)
        return PUBLIC_UNAUTHORIZED_PAGE if @public_url

        UNAUTHORIZED_PAGE
      end

      # A browser on this machine, with web.public_url set: the gate refuses
      # it like every other request, and no trade can fix it here — loopback
      # takes the token as Bearer only, so there is no cookie for it to keep
      # (a cookie for 127.0.0.1 reaches every server on any local port). The
      # page says where to open chi web instead. The origin is this machine's
      # config, not a secret; it is escaped all the same, and no token or
      # link code is in it.
      def direct_public_page
        origin = CGI.escapeHTML(@public_url.origin)
        <<~HTML
          <!doctype html>
          <html lang="en"><head><meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>chi web: open it at its public address</title>
          <style>
            :root { color-scheme: light dark; }
            body { font: 16px/1.5 -apple-system, system-ui, sans-serif; max-width: 30rem; margin: 3rem auto; padding: 0 1rem; }
            a { color: inherit; }
          </style></head>
          <body>
          <h1>chi web</h1>
          <p>chi web is behind an access proxy, so every request needs its access token, this machine's too.
          A browser here can't trade a token for a cookie on 127.0.0.1, so this page can't let you in: open
          chi web at its public address instead.</p>
          <p><a href="#{origin}/">#{origin}/</a></p>
          <p>chi web prints a link to it in its terminal every time it starts.</p>
          </body></html>
        HTML
      end

      def unauthorized_detail(req, reason)
        return "chi web behind the proxy: #{reason || "needs its access token"}" if proxied?(req)

        unless @public_url
          here = LOOPBACK_PEERS.include?(req.get_header("REMOTE_ADDR").to_s)
          return "chi web on the LAN needs its access token#{", on this machine too" if here}"
        end

        detail = "chi web with web.public_url needs its access token, on this machine too"
        direct_public?(req) ? "#{detail}; open its public address #{@public_url.origin}/ instead" : detail
      end

      # Who a refusal is logged as: the peer, or behind a proxy (every peer
      # 127.0.0.1) the client: its identity, else the X-Forwarded-For hop the
      # proxy appended (the last one).
      def refused_peer(req)
        return req.get_header("REMOTE_ADDR").to_s unless proxied?(req)

        identity = @public_url.identity_env && req.env[@public_url.identity_env]
        hop = req.get_header("HTTP_X_FORWARDED_FOR").to_s.split(",").last.to_s.strip
        "proxy:#{[identity.to_s.strip, hop].find { |v| !v.empty? } || "?"}"[0, 200]
      end

      # At most once a minute per peer: a phone with an old link retries.
      # At most REFUSED_LOG_KEYS peers a minute (rotating headers can't fill the log).
      def log_refused(peer, path, reason = nil)
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        due = @refused_mutex.synchronize do
          @refused_logged.delete_if { |_, at| now - at >= REFUSED_LOG_INTERVAL } if @refused_logged.size > 64
          next false if @refused_logged.size >= REFUSED_LOG_KEYS && !@refused_logged.key?(peer)

          last = @refused_logged[peer]
          (last.nil? || now - last >= REFUSED_LOG_INTERVAL).tap { |fresh| @refused_logged[peer] = now if fresh }
        end
        Log.warn(:web, "unauthorized", peer: peer, path: path, **(reason ? { reason: reason } : {})) if due
      end

      # Behind a proxy (web.public_url) the paste box posts the token in the
      # body (POST /api/token): a GET would put it in the URL, the proxy's
      # access log and the history. On this machine the page opens through
      # the proxy too.
      def self.public_unauthorized_page(page)
        page.sub('<form method="get" action="/">', '<form method="post" action="/api/token">')
            .sub("Open the link chi web printed in its terminal (Local on this machine, LAN, or\nProxied behind an auth proxy), or scan its QR code.",
                 "Open the Proxied link chi web printed in its terminal (it works once; chi web again prints a new " \
                 "one), or paste the token from its web-token file.")
      end

      # What a phone sees without the token. The field is for a home-screen
      # web app: it has its own cookies, and the QR code opens the browser.
      UNAUTHORIZED_PAGE = <<~HTML
        <!doctype html>
        <html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>chi web: access token needed</title>
        <style>
          :root { color-scheme: light dark; }
          body { font: 16px/1.5 -apple-system, system-ui, sans-serif; max-width: 30rem; margin: 3rem auto; padding: 0 1rem; }
          input { font: inherit; width: 100%; box-sizing: border-box; padding: .5rem; margin: .5rem 0; }
          button { font: inherit; padding: .4rem 1rem; }
        </style></head>
        <body>
        <h1>chi web</h1>
        <p>This page needs chi web's access token. Open the link chi web printed in its terminal (Local on this machine, LAN, or
        Proxied behind an auth proxy), or scan its QR code.</p>
        <p id="trade" hidden></p>
        <form method="get" action="/">
          <label for="token">Or paste the token:</label>
          <input id="token" name="token" autocomplete="off" autocapitalize="off" spellcheck="false">
          <button type="submit">Open</button>
        </form>
        <script type="module">
          import { tradeFragmentCode } from "/token_fragment.js";
          tradeFragmentCode({ onRefused: (words) => {
            const line = document.getElementById("trade");
            line.textContent = words;
            line.hidden = false;
          } });
        </script>
        </body></html>
      HTML
      PUBLIC_UNAUTHORIZED_PAGE = public_unauthorized_page(UNAUTHORIZED_PAGE).freeze
      private_class_method :public_unauthorized_page

      # Another website's page in the desktop browser can send "simple"
      # requests here (a text/plain POST needs no preflight) and would start
      # sessions that run commands. Refused: any request but GET/HEAD from
      # another site (Sec-Fetch-Site cross-site/same-site, or an Origin other
      # than exactly this server's: another local port and "null" are
      # foreign), and GETs of /api/* the same way (no blind reads, no SSE
      # subscriptions). The page itself is same-origin; curl, Net::HTTP and
      # chi's own clients send neither header and pass. A link followed from
      # another site still opens the page (a top-level GET).
      def cross_site?(env)
        foreign = %w[cross-site same-site].include?(env["HTTP_SEC_FETCH_SITE"].to_s.downcase)
        origin = env["HTTP_ORIGIN"]
        foreign ||= !origin.nil? && !same_origin?(env, origin.downcase)
        return false unless foreign

        !%w[GET HEAD].include?(env["REQUEST_METHOD"]) || env["PATH_INFO"].to_s.start_with?("/api/")
      end

      # The page's own origin: through the proxy only web.public_url's
      # (https), else http://<Host> (or the public origin).
      def same_origin?(env, origin)
        return origin == @public_url.origin if @public_url && proxied?(Rack::Request.new(env))

        origin == "http://#{env["HTTP_HOST"].to_s.downcase}" || public_origin?(origin)
      end

      # The page served through web.public_url (Origin https://<public host>).
      def public_origin?(origin) = !@public_url.nil? && origin.downcase == @public_url.origin

      def cross_origin
        error_response(403, "cross_origin", "requests from other websites are refused")
      end

      def forbidden
        names = ["127.0.0.1", "[::1]", "localhost", @lan && @lan[:ip], @public_url&.host].compact
        names = "#{names[0..-2].join(", ")} and #{names.last}"
        error_response(403, "forbidden", "only the host names #{names} are answered")
      end

      # The page's scope: ?dir=<folder> lists that folder's project (every
      # session when the folder is in no repo). A dir that isn't an existing
      # absolute folder answers 400 before anything else runs. The list is
      # the hub's projection (archived ones too: the page filters them at
      # render), with Session.list's sort, paging and total.
      def handle_list(req)
        return error_response(503, "no_hub", "this chi web has no session hub") unless @hub

        dir, error = scope_dir(req.GET["dir"])
        return error if error

        root = dir && ProjectScope.root_for(dir)
        # Lazy retention sweep (once per 24h)
        @hub.sweep_if_due
        limit = sanitize_limit(req.GET["limit"])
        offset = sanitize_offset(req.GET["offset"])
        all = @hub.snapshot(project_root: root, sort: sanitize_sort(req.GET["sort"]), order: sanitize_order(req.GET["order"]))
        page = all.drop(offset)
        page = page.first(limit) if limit
        headers = { "Content-Type" => "application/json; charset=utf-8", "Cache-Control" => "no-store" }
        headers["X-Total-Count"] = all.size.to_s if limit || offset.positive?
        body = JSON.generate(page)
        headers["Content-Length"] = body.bytesize.to_s
        [200, headers, [body]]
      end

      def handle_projects(req)
        return error_response(503, "no_hub", "this chi web has no session hub") unless @hub

        dir, error = scope_dir(req.GET["dir"])
        return error if error

        current_root = dir && ProjectScope.root_for(dir)
        json_response(200, ProjectList.build(@hub.snapshot, start_dir: start_dir, current_root: current_root))
      end

      def handle_project_create(req)
        body = parse_json(request_body(req))
        return error_response(400, "invalid_json", "invalid JSON body") unless body.is_a?(Hash)

        requested = body["dir"]
        requested = requested.strip if requested.is_a?(String)
        unless requested.is_a?(String) && !requested.empty? && !requested.include?("\0")
          return error_response(400, "invalid_dir", "dir must be an absolute folder")
        end

        home = Dir.home
        dir = if requested == "~"
                home
              elsif requested.start_with?("~/")
                File.join(home, requested.delete_prefix("~/"))
              else
                requested
              end
        return error_response(400, "invalid_dir", "dir must be an absolute folder") unless dir.start_with?("/")

        # One normal form for the decision, the mkdir and the realpath (a `..` after a symlink would differ).
        dir = File.expand_path(dir)
        outcome = ProjectInit.call(dir, home: home, state_dir: default_state_dir)
        return error_response(422, outcome.reason.to_s, outcome.message) if outcome.kind == :refused

        if outcome.kind == :git
          failed = ProjectInit.ensure_folder(dir)
          return error_response(422, failed.reason.to_s, failed.message) if failed
        end
        dir = File.realpath(dir)
        json_response(200, outcome: outcome.kind.to_s, root: outcome.root, dir: dir)
      end

      # A scope folder from the page: [dir, nil] (dir nil when none was
      # given), or [nil, a 400 response] when it isn't an existing absolute
      # folder (a bookmarked worktree deleted since, a typo).
      def scope_dir(value)
        return [nil, nil] if value.nil? || value.to_s.strip.empty?

        dir = value.to_s
        unless dir.start_with?("/") && File.directory?(dir)
          return [nil, error_response(400, "invalid_dir", "not a folder: #{dir}")]
        end

        [File.expand_path(dir), nil]
      end

      # What a second `chi web` probes before starting its own server: this
      # is chi web, and it knows ?dir (features). Its chi version state is
      # {version, installed, available, update_blocked}; newest_workers: the
      # workers it starts run that one, not this chi web's version;
      # session_commands: the routes chi --remote needs
      # (SessionAccessRoutes::FEATURE); remote_attach: the ones a remote
      # attached TUI needs (ATTACH_FEATURE); bound_grants: an invite takes an
      # identity (BOUND_FEATURE). lan: its LAN address, nil when it listens
      # on loopback only; proxy: {identity_header} behind an auth proxy
      # (web.public_url or a tunnel; the header nil when none is trusted),
      # nil without one: the Invite dialog's email field and chi share's
      # warning. A participant gets app, version and features only (#participant_info).
      def handle_info(req)
        return participant_info unless principal(req).owner?

        chi_state = @hub&.chi_state || SessionHub::HUBLESS_STATE
        json_response(200, { app: "chi-web", **chi_state, pid: Process.pid,
                             cwd: Dir.pwd, start_dir: start_dir, features: INFO_FEATURES, lan: @lan && @lan[:ip],
                             proxy: @public_url && { identity_header: @public_url.identity_header } })
      end

      # POST …/participants takes an identity (a grant bound to it): a chi
      # web without it would ignore one and issue an unbound grant, so chi
      # --remote share --identity asks for this first.
      BOUND_FEATURE = "bound_grants"
      # DELETE …/chain, and the plain delete's revive and undo (D2/D5): chi
      # --remote sessions delete --chain asks for this first.
      CHAIN_DELETE_FEATURE = "chain_delete"
      # Delete and archive refuse on running background tasks (409
      # tasks_running) and take stop_tasks: chi --remote sessions
      # delete|archive --stop-tasks asks for this first.
      STOP_TASKS_FEATURE = "stop_tasks"
      # GET …/delete_plan answers for every session (a session in no chain:
      # {chained: false, link}), and a delete takes a plain session's stopped
      # delegates: chi --remote sessions delete --dry-run asks for this first.
      DELETE_PLAN_FEATURE = "delete_plan_all"
      INFO_FEATURES = ["dir", "newest_workers", SessionAccessRoutes::FEATURE, SessionAccessRoutes::ATTACH_FEATURE,
                       BOUND_FEATURE, CHAIN_DELETE_FEATURE, STOP_TASKS_FEATURE, DELETE_PLAN_FEATURE, ASK_FEATURE, ASK_LAST_FEATURE, AskCreate::FEATURE, McpRoute::FEATURE, Delivery::AGENT_FEATURE, ReplyFor::FEATURE, PeerMailbox::FEATURE].freeze

      # The models a new session can start on, spelled as chi spells them
      # elsewhere: bare for the default host (what default.model holds), and
      # host:model for another host. The default is the configured model, or
      # what spawn_session gives a session today. The hosts' lists come from
      # the registry's cache (60 s; 10 min for a remote host); the route waits
      # a bounded time for a fresh listing and answers with what it has, a
      # host that failed or the wait running out noted in +warning+, never a
      # failure: the default alone is enough for the page.
      # GET /api/history: the prompt history the TUI's ↑ walks, which the
      # composer's ↑/↓ share (PromptHistory), oldest first.
      def handle_history(_req)
        json_response(200, { entries: PromptHistory.entries })
      end

      # A line the page sent, once the worker took it, into the shared prompt
      # history; "history": false (an image-only send's placeholder text)
      # keeps it out. A failed write never fails the send. There's no scratch
      # check: a scratch session is refused before any delivery
      # (SessionManager::ScratchSession, an OwnedByTUI: 409).
      def record_history(body, line)
        return if body["history"] == false
        return if SessionCommandCatalog.builtin_registry.private_args?(line.to_s) # /callback's argument stays out

        PromptHistory.append(line.to_s)
      rescue StandardError => e
        Log.warn(:web, "history_write_failed", error: e.class.name, msg: e.message)
      end

      def handle_models(_req)
        default = Degrade.call(:web, "default_model_unresolved") { ModelProfile.required_model_name }
        warnings = []
        begin
          registry = host_registry
          results = await_model_lists(registry)
          warnings << "the hosts are still listing their models" if results.nil?
          listing = results && ModelCatalog.listing(results, registry: registry)
          warnings.concat(listing.warnings) if listing
          # The web's spelling, the served rows, the default (ModelCatalog.web_models).
          models, default = ModelCatalog.web_models(listing, registry: registry, default: default)
        rescue StandardError => e
          warnings << e.message
        end
        models ||= default ? [{ name: default, host: nil, id: default }] : []
        add_sampling(models, registry)
        payload = { default: default, models: models, default_host: registry&.default_entry&.name }
        payload[:warning] = warnings.join("; ") unless warnings.empty?
        toolkits = toolkits_listing(registry)
        payload[:toolkits] = toolkits if toolkits
        json_response(200, payload)
      end

      # Kits the web never offers: a delegate child's, and ToolkitSuggest's
      # defer sentinel.
      PICKER_HIDDEN_KITS = [Toolkit::CHILD, ToolkitSuggest::UNDECIDED].freeze

      # The start page's toolkit picker: {default:, suggest:, kits: [{name,
      # description?}]}. Built-in and config kits only (a bundle's load in
      # the worker), less PICKER_HIDDEN_KITS and any kit a new session would
      # refuse (Toolkit.check_new!) or that doesn't resolve (a base that is a
      # bundle kit); the configured default always listed, first when it
      # isn't one of them. +suggest+: "on" only when the worker would ask
      # (toolkit.suggest.mode on, a System 1 host, at least 2 described
      # candidates), else the mode ("audit") or "off". nil when it can't be
      # read: the picker stays hidden.
      def toolkits_listing(registry)
        default = Toolkit.configured.name
        config = Toolkit.config_kits
        kits = Toolkit.kits(config: config)
        listed = kits.values.filter_map do |kit|
          next if PICKER_HIDDEN_KITS.include?(kit.name) || !ToolkitSuggest.resolves?(kit.name, kits)
          next unless new_session_kit?(kit.name, config)

          kit.description.to_s.empty? ? { name: kit.name } : { name: kit.name, description: kit.description }
        end
        listed.unshift({ name: default }) if listed.none? { |kit| kit[:name] == default }
        { default: default, suggest: toolkit_suggest_mode(registry, kits, default), kits: listed }
      rescue StandardError => e
        Log.warn(:web, "toolkits_listing_failed", error: e.class.name, msg: e.message)
        nil
      end

      def new_session_kit?(name, config)
        Toolkit.check_new!(Toolkit.new(name: name), config: config)
        true
      rescue Toolkit::Refused
        false
      end

      def toolkit_suggest_mode(registry, kits, default)
        mode = Config.get("toolkit.suggest.mode").to_s.strip.downcase
        return mode == "audit" ? "audit" : "off" unless mode == "on"
        return "off" if ToolkitSuggest.candidates(kits, default_name: default).size < 2
        return "off" unless SystemOne::Client.from_config(host_registry: registry, mode: "on", tag: :toolkit)

        "on"
      end

      # Each model's configured sampling as /model words it ("temperature=0.6
      # (hosts.work)"), on the models that have some: the picker's tooltip;
      # and each model's LLM context (LLMContextStrategy::Explained#summary).
      # A config that can't be read leaves the list as it is.
      def add_sampling(models, registry)
        Degrade.call(:web, "model_sampling_unreadable") do
          return if registry.nil? || models.empty?

          settings = ModelSettings.all
          models.each do |model|
            effective = EffectiveModel.of(registry, ModelChoice.new(name: model[:name], typed: model[:name]), models: settings)
            summary = SamplingSettings.summary(effective.lookup)
            model[:sampling] = summary if summary
            add_llm_context(model, effective)
            add_thinking(model, effective)
          end
        end
      end

      # The LLM context +model+ starts under (the start page's ⚙ panel);
      # one that can't be read leaves this model without (the key absent),
      # not the others.
      def add_llm_context(model, effective)
        explained = effective.llm_context_explained({})
        model[:llm_context] = explained.summary(nil) if explained
      end

      # The thinking level +model+ starts at, with where it came from (the
      # start page's ⚙ panel; SettingExplained#summary, no session); one
      # that can't be read leaves this model without (the key absent).
      def add_thinking(model, effective)
        explained = effective.thinking_explained(own: nil)
        model[:thinking] = explained.summary if explained
      end

      # The served model a session's last generation reported (analytics.json,
      # SessionMetrics#persist), for a session no worker runs: shown only
      # while the name it answered is still the session's model, as
      # Engine#served_model does, with the host whose served: expects it.
      # {} when none applies.
      def saved_served_model(session, persisted)
        Degrade.call(:web, "served_model_unreadable", fallback: {}) do
          served = persisted["served_model"]
          model = session.model_name.to_s
          return {} unless served.is_a?(String) && !served.empty? && !model.empty?

          registry = host_registry
          asked = registry.sent_model_id(model)
          return {} unless persisted["served_model_for"] == asked

          { served_model: served, served_model_for: asked, served_expected_by: saved_served_expected_by(registry, model, served) }
        end
      end

      # See ServedModel.expected_by; nil when the model doesn't resolve (the
      # mismatch still shows).
      def saved_served_expected_by(registry, model, served)
        Degrade.call(:web, "served_expected_by_unresolved") do
          ServedModel.expected_by(registry.resolve(model), served)
        end
      end

      # The shared registry (HostRegistry.current: built again when
      # config.yml's hosts: changed), so the model picker lists a host added
      # while chi web runs. An injected registry (specs) stays.
      def host_registry
        @models_mutex.synchronize do
          next @registry if @registry_given

          current = HostRegistry.current
          unless current.equal?(@registry)
            @registry = current
            @models_thread = nil # a listing of the old hosts
          end
          @registry
        end
      end

      # The hosts' model lists (cached ones as they are), or the last complete
      # listing (nil when there is none) when this one is not done within the
      # wait. One listing runs at a time; a request that finds one running
      # waits on it. A listing that raised raises here.
      def await_model_lists(registry)
        thread = @models_mutex.synchronize do
          unless @models_thread&.alive?
            @models_thread = Thread.new { registry.list_all_models(force: false) }
            @models_thread.report_on_exception = false
          end
          @models_thread
        end
        thread.join(@models_wait_timeout) ? thread.value : registry.cached_results
      end

      def sanitize_sort(val)
        %w[created_at updated_at].include?(val.to_s) ? val.to_s : "updated_at"
      end

      def sanitize_order(val)
        %w[asc desc].include?(val.to_s) ? val.to_s : "desc"
      end

      def sanitize_limit(val)
        return nil if val.nil? || val.to_s.strip.empty?

        n = val.to_i
        return nil if n <= 0

        [n, 1000].min
      end

      def sanitize_offset(val)
        return 0 if val.nil? || val.to_s.strip.empty?

        n = val.to_i
        n.positive? ? n : 0
      end

      # Hand a request to the session's live Bridge (+client+, nil without
      # one) and map its reply. The block gets the reply and answers the
      # statuses its route knows (nil for the rest); every relay maps the
      # rest the same way: 408 deadline_passed or a read timeout → 504
      # worker_timeout (+what+ didn't happen), a 404 for a route the worker
      # doesn't have → 501 not_supported (it runs an older chi that +cant+;
      # 501, not 503: it is live, and the page reads 503 as "not running"),
      # another unmapped status → 502 bridge_error with the worker's detail
      # (a live worker that failed the request; never 503, which the page
      # reads as "session not running"), and only no live bridge, a refused
      # connection or one that says it isn't this session's → 503 not_live.
      # @param request [#call] sends with the client, answers its Response
      def relay(id, client, request, what:, cant:)
        return not_live(id) unless client

        reply = request.call(client)
        # Not the route's own 403 (a parent's option refused): the worker
        # asked for a secret this chi web didn't send.
        return error_response(502, BridgeSecret::ERROR, BridgeSecret.refused(id)) if reply.secret_refused?

        mapped = yield(reply)
        return mapped if mapped

        case reply.status
        when 408 then worker_timeout(what)
        when 404
          return not_live(id) if reply.json&.dig("error") == "unknown_session"

          error_response(501, "not_supported", BridgeClient.stale_worker_message(id, cant: cant))
        else bridge_error(reply, what)
        end
      rescue Errno::ETIMEDOUT
        worker_timeout(what)
      rescue SystemCallError, IOError, SocketError
        not_live(id)
      end

      def not_live(id)
        error_response(503, "not_live", WorkerLink.not_live(id))
      end

      # A live worker refused or failed the request (a 500 in its handler, a
      # status this route doesn't know): 502, with its detail when it sent
      # one. 503 would have the page say the session isn't running, which is
      # untrue and sends the user to restart a healthy worker.
      def bridge_error(reply, what)
        detail = reply_detail(reply, "#{what}: the session's worker answered #{reply.status}")
        error_response(502, "bridge_error", detail)
      end

      # The Bridge's detail for a refusal, or +fallback+.
      def reply_detail(reply, fallback)
        reply.json&.dig("detail") || fallback
      end

      # The worker didn't take a request in time: its read timed out, or the
      # Bridge read it after its deadline (408 deadline_passed) and dropped
      # it. Either way +what+ didn't happen, and a frozen worker that wakes
      # won't do it (BridgeClient::DEADLINE_SHARE).
      def worker_timeout(what)
        error_response(504, "worker_timeout", "the session's worker did not answer, so #{what}")
      end

      # The session's Bridge, waiting briefly (5 s, or +within+ an ask's left) for one a resume just spawned.
      # @return [BridgeClient, nil]
      def live_bridge_client(id, within: 5.0)
        link = worker_link(id)
        link = await_worker_link(id, timeout: [@bridge_wait_timeout.to_f, within].min.clamp(0.0..)) unless link.live?
        link_client(id, link)
      end

      # The process holding the session (an OwnerLock::Owner), or nil. A worker always runs a Bridge; a TUI (plain `chi`) doesn't share.
      def session_owner(id)
        Degrade.call(:web, "session_owner_unreadable") do
          @manager.session_owner(id, state_dir: @state_dir)
        end
      end

      # ── Attached context (ContextSources): the session bar's chips ───────
      # A source's command isn't shown (the page may be on a phone over the
      # LAN), and the web adds a URL only, through an installed bundle's
      # provider (ContextProviders): never a command.

      # GET /api/sessions/:id/context: the sources this session sees, muted
      # ones marked, with what the chips show, never a command. ?full=1
      # (chi context ls from another machine, SessionAccess::Remote): each
      # source as it was added too, its command included (#context_row), and
      # a project's source a session's own of its name shadows, marked
      # shadowed, and the session's candidates with their status. +chips+:
      # the bundles' own chips (PluginChipRows).
      def handle_context_list(req, id)
        session = @session_class.load(id, state_dir: default_state_dir)
        own = ContextSources.session_location(id, state_dir: default_state_dir)
        subs = own.subscriptions
        full = truthy_param?(req.GET["full"])
        labels = context_group_labels
        rows = attached_context(session, shadowed: full).map { |attached| context_row(attached, own, subs, full: full, labels: labels) }
        body = { session_id: id, sources: rows, can_add_url: ContextProviders.any?, chips: plugin_chip_rows(id) }
        # The candidates too, for chi context ls (no UI shows them yet).
        if full
          body[:candidates] = ContextCandidates.with_status(id, project_root: session.project_root, project_id: session.project_id,
                                                            state_dir: default_state_dir)
                                               .map { |candidate, status| candidate.to_h.merge("name" => candidate.name, "status" => status) }
        end

        json_response(200, body)
      end

      # GET /api/sessions/:id/context/:name: one source with its text
      # (?full=1: as the list's).
      def handle_context_show(req, id, name)
        session = @session_class.load(id, state_dir: default_state_dir)
        attached = find_context(session, name) or return error_response(404, "context_missing", "no source #{name[0, 40]}")
        own = ContextSources.session_location(id, state_dir: default_state_dir)
        row = context_row(attached, own, own.subscriptions, full: truthy_param?(req.GET["full"]), labels: context_group_labels)
        json_response(200, row.merge(text: attached.snapshot.text))
      end

      # POST /api/sessions/:id/context: a source attached to this session.
      # {url, why, hint}: the one an installed bundle's provider makes of
      # +url+ (the page's only kind). As chi context add: {name, push: true,
      # why, hint}, a source chi context push fills, or {name, cmd, every,
      # why, hint}, a command chi runs every so often. added_by: "cli" or
      # "agent" (chi context's), else "web". movable (any kind; optional):
      # whether a continue or a fork takes it (Source#movable?). 201
      # {status: "attached", name, movable: the source's, derived when not
      # given}; 400 invalid_json or invalid_source (a bad name, every or
      # movable), 422 not_a_url or no_provider, 409 exists.
      def handle_context_add(req, id)
        session = @session_class.load(id, state_dir: default_state_dir)
        body = parse_json(request_body(req))
        return error_response(400, "invalid_json", CONTEXT_ADD_BODIES) unless body.is_a?(Hash)
        unless [nil, true, false].include?(body["movable"])
          return error_response(400, "invalid_source", "movable is true or false")
        end
        return context_add_named(id, body) if body.key?("name")
        return error_response(400, "invalid_json", CONTEXT_ADD_BODIES) unless body["url"].is_a?(String)

        url = body["url"].strip
        return error_response(422, "not_a_url", "give an http(s) URL") unless url.match?(%r{\Ahttps?://\S+\z})

        resolved = ContextProviders.resolve(url)
        return error_response(422, "no_provider", "no installed bundle resolves #{url[0, 200]}") unless resolved

        own = ContextSources.session_location(session.id, state_dir: default_state_dir)
        source = ContextChange.under(session.id, state_dir: default_state_dir) do
          own.add(web_source(resolved, body, own.scope))
        end
        json_response(201, { status: "attached", name: resolved.name, movable: source.movable? })
      rescue ContextProviders::Invalid => e
        error_response(422, "no_provider", e.message)
      rescue ContextSources::Held => e
        error_response(423, "context_busy", e.message)
      rescue ContextSources::Invalid => e
        error_response(409, "exists", e.message)
      end

      CONTEXT_ADD_BODIES = "give {url, why}, {name, push: true, why, hint} or {name, cmd, every, why, hint}"

      # A --push or --cmd source (chi context add NAME), checked as chi
      # context checks it, attached through SessionAccess::Local.
      def context_add_named(id, body)
        name, cmd, push, every = body.values_at("name", "cmd", "push", "every")
        unless name.is_a?(String) && ((push == true) ^ cmd.is_a?(String)) && (every.nil? || every.is_a?(Integer))
          return error_response(400, "invalid_json", CONTEXT_ADD_BODIES)
        end
        return error_response(400, "invalid_source", "every is for a cmd source") if push && every
        return error_response(400, "invalid_source", "cmd is empty") if cmd && cmd.strip.empty?

        source = begin
          ContextSources.check_name!(name)
          ContextSources::Source.new(name: name, cmd: cmd, every_seconds: ContextSources.check_every!(every),
                                     why: context_line(body["why"]), hint: context_line(body["hint"]), scope: nil,
                                     added_by: context_added_by(body), created_at: Time.now.utc.iso8601,
                                     movable: body["movable"])
        rescue ContextSources::Invalid => e
          return error_response(400, "invalid_source", e.message)
        end
        session_access.context_add(context_target(id), source)
        json_response(201, { status: "attached", name: name, movable: source.movable? })
      end

      def context_line(value) = ContextSources.one_line(value.is_a?(String) ? value : nil, ContextSources::LINE_MAX_CHARS)
      def context_added_by(body) = %w[cli agent].include?(body["added_by"]) ? body["added_by"] : "web"

      def web_source(resolved, body, scope)
        ContextSources::Source.new(name: resolved.name, cmd: resolved.cmd, every_seconds: resolved.every_seconds,
                                   why: context_line(body["why"]) || resolved.why,
                                   hint: context_line(body["hint"]) || resolved.hint, scope: scope,
                                   added_by: context_added_by(body), created_at: Time.now.utc.iso8601,
                                   provider: resolved.bundle, movable: body["movable"])
      end

      # DELETE /api/sessions/:id/context/:name: the session's own source is
      # detached; a project's is muted for this session only (the page's
      # ×). With ?own=1 (chi context rm) only the session's own is
      # detached: a project's is 409 project_source, as chi context rm
      # refuses it.
      def handle_context_delete(req, id, name)
        return context_remove_own(id, name) if truthy_param?(req.GET["own"])

        session = @session_class.load(id, state_dir: default_state_dir)
        attached = find_context(session, name) or return error_response(404, "context_missing", "no source #{name[0, 40]}")
        if attached.location.session?
          ContextChange.under(id, state_dir: default_state_dir) { attached.location.remove(attached.name) }
          json_response(200, { status: "detached", name: attached.name })
        else
          ContextSources.session_location(id, state_dir: default_state_dir).mute(attached.name)
          json_response(200, { status: "muted", name: attached.name })
        end
      rescue ContextSources::Held => e
        error_response(423, "context_busy", e.message)
      end

      def context_remove_own(id, name)
        case session_access.context_remove(context_target(id), name)
        when :removed then json_response(200, { status: "detached", name: name })
        when :project
          error_response(409, "project_source", ContextCommand.project_source_message(name))
        else error_response(404, "context_missing", "no source #{name[0, 40]}")
        end
      rescue ContextSources::Held => e
        error_response(423, "context_busy", e.message)
      rescue ContextSources::Invalid
        error_response(404, "context_missing", "no source #{name[0, 40]}")
      end

      def attached_context(session, shadowed: false)
        ContextSources.attached(session.id, project_root: session.project_root, project_id: session.project_id,
                                            state_dir: default_state_dir, shadowed: shadowed)
      end

      # @return [ContextSources::Attached, nil]
      def find_context(session, name)
        ContextSources.check_name!(name)
        attached_context(session).find { |attached| attached.name == name }
      rescue ContextSources::Invalid
        nil
      end

      # A source's row: what the page's chips show; provider: its bundle
      # (Source#provider), group: that bundle's context_group label (null:
      # none; +labels+ reads a bundle once per request). +full+ (chi context
      # ls and show from another machine, SessionAccess::Remote): also the
      # source as it was added (source: Source#to_h, its command too) and
      # the snapshot (Snapshot#to_h without its text), and shadowed.
      def context_row(attached, own, subs, full: false, labels: context_group_labels)
        source = attached.source
        snapshot = attached.snapshot
        row = { name: source.name, scope: source.scope, kind: source.push? ? "push" : "cmd", every_seconds: source.every_seconds,
                why: source.why, hint: snapshot.hint || source.hint, summary: snapshot.summary, error: snapshot.error,
                fetched_at: snapshot.fetched_at, has_text: snapshot.text?, muted: own.muted?(source.name),
                unread: snapshot.text? && subs[source.name]&.read != snapshot.revision,
                provider: source.provider, group: source.provider && labels[source.provider] }
        return row unless full

        row.merge(source: source.to_h, snapshot: snapshot.to_h.except("text", :text), shadowed: attached.shadowed)
      end

      # Each bundle's context_group label, read once for the hash's life (a request).
      def context_group_labels = Hash.new { |labels, bundle| labels[bundle] = ContextProviders.group_label(bundle) }

      def handle_stream(req, id)
        # Validate session exists
        begin
          session = @session_class.load(id, state_dir: default_state_dir)
        rescue ArgumentError
          return session_not_found(id)
        end
        # Its terminal's alone: a tab's stream would keep its worker up.
        return scratch_refused(id) if session.scratch

        link = worker_link(id)
        if link.is_a?(WorkerLink::Starting)
          return error_response(503, "not_live", format(LaunchMode::BRIDGE_LATE, id)) if link.stuck

          link = await_worker_link(id, timeout: [@bridge_wait_timeout.to_f, 2.0].min)
        end
        return stream_link_error(id, link) unless link.live?

        client = link_client(id, link)
        filter = stream_filter(req, id)
        query = participant_view?(req) ? participant_stream_query(req) : stream_query(req)
        opened = client.open_stream(query: query, last_event_id: req.env["HTTP_LAST_EVENT_ID"])
        return stream_open_error(id, opened) unless opened.is_a?(BridgeClient::StreamOpen::Opened)

        handed_off = false
        begin
          headers = {
            "Content-Type" => "text/event-stream",
            "Cache-Control" => "no-cache",
            "Connection" => "keep-alive",
            "X-Accel-Buffering" => "no"
          }

          # Handlers that buffer enumerable bodies before responding (rackup's
          # WEBrick does `body.each` to completion) hang forever on an unbounded
          # SSE body — the browser never even receives the status line. When the
          # handler supports hijacking, stream frames straight to the socket
          # instead of returning an enumerable.
          if req.env["rack.hijack?"]
            hijack = sse_hijack(id, req, client, opened, filter)
            handed_off = true
            return [200, headers.merge("rack.hijack" => hijack), []]
          end

          body = proxy_stream_body(id, req, client, opened, filter)
          handed_off = true
          [200, headers, body]
        ensure
          opened.sock.close unless handed_off
        end
      end

      # The one ProxyStreamBody both of #handle_stream's transports send:
      # the session's Bridge stream, through the request principal's frame
      # filter (#stream_filter).
      def proxy_stream_body(_id, req, client, opened, filter)
        query = participant_view?(req) ? participant_stream_query(req) : stream_query(req)
        ProxyStreamBody.new(client: client, opened: opened, query: query, headers: req.env,
                            server_running: stream_running(principal(req)), filter: filter)
      end

      # What a request's stream goes through on its way from the Bridge:
      # nil, the raw bytes unchanged, for the owner; a participant's goes
      # through ParticipantStreamFilter. A filter is anything with #call(chunk) ->
      # String (nil or "" sends nothing); see ProxyStreamBody.
      def stream_filter(req, id)
        return nil unless participant_view?(req)

        participant_stream_filter(req, id)
      end

      # GET /api/events: the session list as one SSE stream per tab. The
      # first frame is the hub's snapshot (scoped by ?dir= as the list is,
      # with chi's version),
      # then `session` for an upsert, `session_gone` for a removal and `chi`
      # when the newest installed chi changed, with
      # a `: ping` while idle. Frame ids are the hub's seq, for the log's
      # sake: there is no replay, a reconnect starts with a fresh snapshot.
      def handle_events(req)
        return error_response(503, "no_hub", "this chi web has no session hub") unless @hub

        dir, error = scope_dir(req.GET["dir"])
        return error if error

        root = dir && ProjectScope.root_for(dir)
        headers = {
          "Content-Type" => "text/event-stream",
          "Cache-Control" => "no-cache",
          "Connection" => "keep-alive",
          "X-Accel-Buffering" => "no"
        }
        body = EventsBody.new(hub: @hub, project_root: root, heartbeat: @events_heartbeat, capacity: @events_queue,
                              server_running: @server_running)
        # As handle_stream: hijack when the handler offers it (rackup's
        # WEBrick buffers enumerable bodies), else an enumerable body.
        if req.env["rack.hijack?"]
          hijack = lambda do |io|
            body.each do |chunk|
              io.write(chunk)
              io.flush
            end
          rescue Errno::EPIPE, Errno::ECONNRESET, IOError
            nil # the tab went away
          end
          return [200, headers.merge("rack.hijack" => hijack), []]
        end

        [200, headers, body]
      end

      # The stream's query as the worker's Bridge gets it ("?..." or ""):
      # every parameter but `raw`. `?raw=1` is the worker port's debugging view
      # (a chunk's provider payload); a browser never gets it through here.
      # Keys are compared decoded, as the Bridge reads them.
      def stream_query(req)
        pairs = req.query_string.to_s.split("&").reject do |pair|
          URI.decode_www_form_component(pair.split("=", 2).first.to_s) == "raw"
        rescue ArgumentError
          false
        end
        pairs.empty? ? "" : "?#{pairs.join("&")}"
      end

      # Rack hijack lambda (env["rack.hijack?"] truthy): pipes the bridge's SSE
      # frames directly to the client socket until it disconnects. The handler
      # (WEBrick via rackup) has already sent the status line + headers, so
      # only body bytes go to the socket here.
      def sse_hijack(id, req, client, opened, filter)
        # Made before the status line goes out: a principal with no filter
        # is refused (#stream_filter), never streamed.
        body = proxy_stream_body(id, req, client, opened, filter)
        lambda do |io|
          body.each { |chunk| io.write(chunk) }
        rescue Errno::EPIPE, Errno::ECONNRESET, IOError
          nil # client went away — end the stream quietly
        rescue StandardError => e
          Log.warn(:web, "proxy_failed", sid: id, port: client.port, error: e.class.name, msg: e.message)
          nil
        ensure
          body.close
        end
      end

      # Bounded wait for a freshly-spawned worker's Bridge so the response
      # hands the client a live transport without client-side polling (the
      # web's WorkerLink.await: #worker_link polled). Returns the first Live,
      # else the last outcome (None when +timeout+ allows no wait): the
      # session still exists; EventSource auto-reconnect covers late binders.
      # @return [WorkerLink::Live, WorkerLink::None, WorkerLink::Stale]
      def await_worker_link(session_id, timeout: @bridge_wait_timeout)
        return WorkerLink::None.new if timeout.nil? || timeout <= 0

        WorkerLink.await(session_id, session_dir: @session_class.session_dir(session_id, state_dir: default_state_dir),
                         timeout: timeout, interval: BridgeClient::SPAWN_POLL_INTERVAL,
                         give_up: lambda do |outcome|
                           outcome.is_a?(WorkerLink::Leaving) || outcome.is_a?(WorkerLink::Stale) ||
                             outcome.is_a?(WorkerLink::Skew) ||
                             (outcome.is_a?(WorkerLink::Starting) && outcome.stuck)
                         end)
      end

      def stream_link_error(id, link)
        return error_response(502, "worker_newer", link.message(id)) if link.is_a?(WorkerLink::Skew)
        if link.is_a?(WorkerLink::Starting) && link.stuck
          return error_response(503, "not_live", format(LaunchMode::BRIDGE_LATE, id))
        end
        if link.is_a?(WorkerLink::Leaving)
          return json_response(503, { error: "not_live", detail: WorkerLink.not_live(id),
                                      leaving: true, leave_seconds: link.left.round(1) })
        end

        error_response(503, "not_live", WorkerLink.not_live(id))
      end

      def stream_open_error(id, outcome)
        return error_response(503, "not_live", WorkerLink.unanswered(id)) if outcome.is_a?(BridgeClient::StreamOpen::Unreachable)
        return error_response(503, "not_live", WorkerLink.not_live(id)) if outcome.reason == :unknown_session
        return error_response(502, BridgeSecret::ERROR, BridgeSecret.refused(id)) if outcome.reason == :bridge_secret

        error_response(502, "bridge_error", outcome.detail || "the session's worker answered #{outcome.status}")
      end

      # The session's worker link (WorkerLink.resolve; stale sidecars are
      # removed): read again for every request, so a respawned worker's port
      # and secret are the ones used.
      # @return [WorkerLink::Live, WorkerLink::None, WorkerLink::Stale]
      def worker_link(session_id)
        dir = @session_class.session_dir(session_id, state_dir: default_state_dir)
        WorkerLink.resolve(dir, unlink: true)
      rescue StandardError
        WorkerLink::None.new
      end

      # @return [BridgeClient, nil] a client for the session's live Bridge
      def bridge_client(session_id) = link_client(session_id, worker_link(session_id))

      # @return [BridgeClient, nil] +link+'s client when it is Live
      def link_client(session_id, link) = link.live? ? link.client(session_id, host: DEFAULT_HOST) : nil

      # GET a read path of the session's live Bridge (+path+: "state",
      # "snapshot", "stats", ...).
      # @return [Hash, nil] parsed JSON body, or nil when no live bridge / timeout.
      def bridge_get_json(session_id, path)
        bridge_client(session_id)&.get_json(path)
      end

      # GET a read path of the session's live Bridge with its status
      # (BridgeClient#get).
      # @return [Array(Integer, Object)] [status, parsed body]; [nil, nil]
      #   with no live bridge or no reply
      def bridge_get(session_id, path)
        client = bridge_client(session_id)
        client ? client.get(path) : [nil, nil]
      end

      # Monotonic SSE cursor for a live bridge session, else nil.
      def bridge_event_seq(session_id)
        bridge_client(session_id)&.event_seq
      end

      def serve_index(req)
        path = File.join(@public_dir, "index.html")
        if File.file?(path)
          # A block: a preset's \& or \' is text, never a backreference.
          body = File.read(path).sub("<body>") { "<body #{index_data_attributes(req)}>" }
          [200, {
            "Content-Type" => "text/html; charset=utf-8",
            "Content-Length" => body.bytesize.to_s,
            "Cache-Control" => "no-store, no-cache, must-revalidate, max-age=0",
            "Pragma" => "no-cache",
            "Expires" => "0"
          }, [body]]
        else
          [200, { "Content-Type" => "text/html" }, ["<h1>Chi Web</h1><p>Public dir missing: #{@public_dir}</p>"]]
        end
      end

      def serve_static(req)
        # Serve files under public_dir for /assets/* and bare paths
        rel = req.path_info.sub(%r{\A/(assets|public)/}, "")
        rel = req.path_info.delete_prefix("/") if rel == req.path_info
        # Prevent directory traversal
        rel = rel.split("/").reject { |p| p == ".." || p.empty? }.join("/")
        full = File.join(@public_dir, rel)
        if File.file?(full) && full.start_with?(@public_dir)
          revalidated_body(req, File.binread(full), mime_type(full))
        else
          not_found(path: req.path_info, reason: SessionAccess::Contract::NO_ROUTE)
        end
      end

      # no-cache + a content ETag: the browser revalidates every asset
      # (the ES-module imports too) and gets a cheap 304 while it is
      # unchanged, so a gem upgrade + chi web restart takes effect on the
      # next load instead of after max-age runs out.
      def revalidated_body(req, body, content_type)
        etag = %("#{Digest::SHA256.hexdigest(body)[0, 32]}")
        headers = { "Cache-Control" => "no-cache", "ETag" => etag }
        return [304, headers, []] if etag_match?(req.get_header("HTTP_IF_NONE_MATCH"), etag)

        [200, headers.merge("Content-Type" => content_type, "Content-Length" => body.bytesize.to_s), [body]]
      end

      def etag_match?(if_none_match, etag)
        return false if if_none_match.nil?

        if_none_match.split(",").map { |t| t.strip.delete_prefix("W/") }.any? { |t| t == "*" || t == etag }
      end

      def mime_type(path)
        case File.extname(path).downcase
        when ".html" then "text/html; charset=utf-8"
        when ".js" then "application/javascript; charset=utf-8"
        when ".css" then "text/css; charset=utf-8"
        when ".json" then "application/json; charset=utf-8"
        when ".svg" then "image/svg+xml"
        when ".png" then "image/png"
        when ".webmanifest" then "application/manifest+json"
        else "application/octet-stream"
        end
      end

      # status is turn state (idle/running): SessionSummary.displayed_status.
      def displayed_status(session, snapshot = nil, owner: session_owner(session.id))
        SessionSummary.displayed_status(session, snapshot, owner: owner)
      end

      # @param owner [OwnerLock::Owner, nil] #session_owner; its kind is shown as `owner`
      def session_to_json(s, status: s.status, owner: nil)
        SessionSummary.build(s, status: status, owner: owner,
                                session_dir: @session_class.session_dir(s.id, state_dir: default_state_dir),
                                registry: host_registry, compat_version: @hub&.installed || VERSION)
      end

      def parse_json(str)
        return nil if str.nil? || str.strip.empty?

        JSON.parse(str)
      rescue JSON::ParserError
        nil
      end

      def parse_since(val)
        return nil if val.nil? || val.to_s.strip.empty?

        # Try ISO8601, then float timestamp
        Time.iso8601(val.to_s)
      rescue ArgumentError
        Degrade.call(:web, "since_unparsable") { Time.at(Float(val.to_s)) }
      end

      def default_state_dir
        @state_dir || Session.default_state_dir
      end

      # The folder chi web starts in (StartDir), the cwd when none was given.
      def start_dir = @start_dir || Dir.pwd

      # The sessions folder as the page shows it: ~ for the home folder.
      def sessions_dir_label
        home_label(File.expand_path(default_state_dir))
      end

      def home_label(dir) = Paths.tilde(dir)

      # <body> data for the page: where sessions are stored, where an
      # all-view new chat starts (the start folder), the home folder, and,
      # when ?dir names a folder in a repo, that project's name and root. A
      # bad dir adds nothing here: the list call answers 400 and the page
      # says so.
      # Without ?dir (and without ?scope=all) the page is the start folder's
      # project view when that folder is in a repo: data-scope-dir names it
      # for the page (the URL stays bare, so a token's 303, a link code's
      # #code= and the app's start_url "/" all land there). ?dir= beats
      # ?scope=all.
      def index_data_attributes(req)
        return participant_index_data(req) unless principal(req).owner?

        # version: the chi that served the page; the events snapshot names
        # the one serving now (an upgraded chi web after a reconnect).
        attrs = { "sessions-dir" => sessions_dir_label, "server-dir" => home_label(start_dir), "version" => Samagotchi::VERSION }
        # The owner's home: a claim link's quote reads it "~", as a
        # participant's page shows it (claim_link.js).
        attrs["home"] = Dir.home
        # Only when on: the page reads its presence.
        attrs["working-set"] = "1" if working_set?(req.GET["working_set"])
        # The opt-in reload check (reload_check.js): only when on.
        attrs["reload-check"] = "1" if @reload_check
        attrs["block-fix"] = @block_fix
        attrs.merge!(stage_collapsed_data)
        attrs.merge!(annotate_presets_data)
        # Who looks and what they may do (Viewer; viewer.js reads it at boot).
        attrs.merge!(Viewer.for(principal(req)).body_attributes)
        dir, = scope_dir(req.GET["dir"])
        unless dir
          dir = default_scope_dir(req)
          attrs["scope-dir"] = dir if dir
        end
        root = dir && ProjectScope.root_for(dir)
        if root
          attrs["project-name"] = File.basename(root)
          attrs["project-dir"] = home_label(root)
        elsif dir.nil?
          # The all view's way back: the project view it came from
          # (?from=), else the project chi web starts in.
          back, = scope_dir(req.GET["from"])
          back ||= start_dir
          if (back_root = ProjectScope.root_for(back))
            attrs["back-name"] = File.basename(back_root)
            attrs["back-dir"] = back
          end
        end
        body_data(attrs)
      end

      # A participant's <body> data for index.html: who they are (Viewer), their
      # grant's session and its participant title (the tab's), the version
      # and the Annotate presets, whether the working set is on
      # (web.working_set: their stage's file column, as the owner's) and the
      # stage's fold default (web.stage_collapsed, the owner's).
      # Nothing of the owner's machine: no home, folders, project or way
      # back (sessions-dir, server-dir, home, scope-dir, project-*, back-*).
      def participant_index_data(req)
        grant = principal(req).grant
        attrs = { "version" => Samagotchi::VERSION, "session" => grant.session_id }
        attrs["working-set"] = "1" if working_set?(req.GET["working_set"])
        title = Degrade.call(:web, "participant_title_unreadable", fallback: nil) do
          participant_title(@session_class.load(grant.session_id, state_dir: default_state_dir))
        end
        attrs["session-title"] = title if title
        attrs.merge!(stage_collapsed_data)
        attrs.merge!(annotate_presets_data)
        attrs.merge!(Viewer.for(principal(req)).body_attributes)
        body_data(attrs)
      end

      # +attrs+ as <body> data attributes, each value escaped.
      def body_data(attrs) = attrs.map { |key, value| %(data-#{key}="#{Rack::Utils.escape_html(value)}") }.join(" ")

      # The stage's fold default (web.stage_collapsed) for the page's <body>,
      # the owner's and a participant's (a layout choice, not a secret): only
      # when on; the page reads its presence (session_prefs.js).
      def stage_collapsed_data = @stage_collapsed ? { "stage-collapsed" => "1" } : {}

      # The Annotate presets (web.annotate_presets) for the page's <body>,
      # the owner's and a participant's. Always there: an empty one means
      # no presets, not the default.
      def annotate_presets_data = { "annotate-presets" => @annotate_presets }

      # The folder a bare page (no ?dir, no ?scope=all) is scoped to: the
      # start folder when it is still a folder in a repo, else nil (every
      # session).
      def default_scope_dir(req)
        return nil unless req.GET["dir"].to_s.strip.empty?
        return nil if req.GET["scope"] == "all"

        dir = File.expand_path(start_dir)
        File.directory?(dir) && ProjectScope.root_for(dir) ? dir : nil
      end

      # The working set for this page load: ?working_set=1|0 wins, anything
      # else leaves the config's choice (web.working_set).
      def working_set?(param)
        case param
        when "1" then true
        when "0" then false
        else @working_set
        end
      end

      def json_response(status, payload)
        body = JSON.generate(payload)
        [status, { "Content-Type" => "application/json; charset=utf-8", "Content-Length" => body.bytesize.to_s, "Cache-Control" => "no-store" }, [body]]
      end

      def error_response(status, code, detail)
        json_response(status, { error: code, detail: detail })
      end

      # +reason+: a code beside the error and the words (the static 404's SessionAccess::Contract::NO_ROUTE).
      def not_found(path:, reason: nil)
        json_response(404, { error: "not_found", detail: "not found: #{path}", reason: reason }.compact)
      end

      # 404 not_found for an id (or prefix) that names no session, in
      # Session::NotFound's words (SessionAccess::Remote maps it back).
      def session_not_found(given) = error_response(404, "not_found", Session::NotFound.new(given).message)

      # One tab's GET /api/events: a bounded queue behind a lambda sink,
      # subscribed and snapshotted as one step under the hub's lock, then
      # drained onto the socket. The loop ends when the hub stops or the
      # server leaves :Running (rackup's WEBrick joins every request thread
      # before returning, so a loop that waited on the queue alone would
      # hang Ctrl-C while a tab is open), and when the queue overflowed:
      # the reconnect's snapshot is the recovery.
      class EventsBody
        # Subscribes now: the snapshot is the list as of the request, and
        # what changes between here and the socket queues up behind it.
        def initialize(hub:, project_root:, heartbeat:, capacity:, server_running:)
          @hub = hub
          @project_root = project_root
          @heartbeat = heartbeat
          @server_running = server_running
          @queue = Bridge::BoundedQueue.new(capacity: capacity)
          @handle, @snapshot = @hub.subscribe(->(event) { @queue.push(event) }, snapshot: true, project_root: project_root)
          # Read after subscribing: a change in between is also a queued event.
          @chi_state = @hub.chi_state
        end

        def each
          # The page compares this full chi state with the one it was served by.
          snapshot = { sessions: @snapshot }.merge(@chi_state)
          update_state = @hub.update_state
          snapshot[:chi_update] = update_state if update_state
          yield frame(nil, "snapshot", snapshot)
          last_write = monotonic
          loop do
            event = @queue.pop([@heartbeat, EVENTS_POLL].min)
            if event
              break if @queue.overflow_dropped?

              next unless in_scope?(event)

              yield frame(event.seq, event.type, event.data)
              last_write = monotonic
            else
              # What was queued before the stop still goes out.
              break if @hub.stopped? || !@server_running.call

              if monotonic - last_write >= @heartbeat
                yield ": ping\r\n\r\n"
                last_write = monotonic
              end
            end
          end
        ensure
          close
        end

        # Rack calls it when the body is done with, served or not.
        def close
          @handle.unsubscribe
        end

        private

        # A session outside ?dir's project is not this tab's (its removal
        # still goes out: harmless).
        def in_scope?(event)
          return true if @project_root.nil? || event.type != "session"

          event.data[:session][:project_root] == @project_root
        end

        def frame(id, type, data)
          lines = []
          lines << "id: #{id}" if id
          lines << "event: #{type}"
          JSON.generate(data).each_line { |line| lines << "data: #{line.chomp}" }
          lines.join("\r\n") + "\r\n\r\n"
        end

        def monotonic
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end

      # Proxy body that streams from the per-session Bridge TCP server. It
      # ends when the Bridge closes the stream or, as EventsBody, when the
      # server leaves :Running: rackup's WEBrick joins every request thread
      # before returning, and a read blocked on a quiet worker would hang
      # Ctrl-C of chi web. Without a +filter+ the bytes go through unchanged
      # (the owner's stream); with one, each chunk read from the Bridge goes
      # through it, and what it returns is sent.
      class ProxyStreamBody
        # @param headers [Hash] the request's Rack env; only its Last-Event-ID
        #   is kept (the env carries the token cookie, never held or inspected)
        # @param filter [#call, nil] chunk -> String (nil or "": nothing sent);
        #   it sees the Bridge's reads as they come, not whole frames
        # @param client [BridgeClient] the session's Bridge (App#link_client)
        # @param opened [BridgeClient::StreamOpen::Opened] the socket whose
        #   200 was answered to the caller
        def initialize(client:, opened:, query:, headers:, server_running: -> { true }, filter: nil)
          @client = client
          @opened = opened
          @query = query
          @last_event_id = headers["HTTP_LAST_EVENT_ID"]
          @server_running = server_running
          @filter = filter
        end

        def each(&)
          opened = @opened
          return unless opened

          @client.read_stream(opened, running: @server_running) do |chunk|
            out = @filter ? @filter.call(chunk) : chunk
            yield(out) unless out.nil? || out.empty?
          end
        ensure
          @opened = nil
        end

        def close
          opened = @opened
          @opened = nil
          opened&.sock&.close
        rescue IOError, SystemCallError
          nil
        end
      end
    end
  end
end
