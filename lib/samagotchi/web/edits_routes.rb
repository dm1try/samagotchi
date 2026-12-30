# frozen_string_literal: true

require_relative "../llm_context_batch"
require_relative "../archive_store"
require_relative "../worker_link"
require_relative "request_body"

module Samagotchi
  module Web
    # The list of edits and the user's change of what a session's model is
    # sent (messages-edit P4a; docs/internals/llm-context-edits.md), mixed
    # into App. Owner-only (the route's action is :session_controls, as
    # POST /command's).
    #
    # - GET /api/sessions/:id/edits: the list (LLMContextBatch::List#to_h).
    #   A read starts no worker: a live worker with the feature
    #   (LLMContextBatch::List::FEATURE) answers it from its own view (the
    #   running turn's mid-turn: its waiting forgets are listed), passed on
    #   as is; otherwise, or on its 404 (an older worker), it is built here
    #   from the worker's snapshot messages (they lag a running turn), else
    #   the session file, under the strategy its llm_context summary names
    #   (WorkingSetRoutes#working_set_source: the same source the working
    #   set reads). A failed answer of a worker that has the feature is a 502.
    # - POST /api/sessions/:id/edits {ops, note, dry_run, client_id}: relayed
    #   to the worker's Bridge (Bridge::EditsRoute), which a change and a dry
    #   run both start (a state-changing action runs the session; the page's
    #   question asks the worker for its numbers). A dry run's answer is 200,
    #   a change's 202 accepted with its command_id. A worker older than the
    #   route answers 404: 501 not_supported with the restart words
    #   (BridgeClient.stale_worker_message), as a missing feature does.
    module EditsRoutes
      ROUTES = [
        ["GET", %r{\A/api/sessions/([^/]+)/edits\z}, :handle_edits, :session_controls, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/edits\z}, :handle_edits_change, :session_controls, :session]
      ].freeze
      # The worker's answers passed on as they are.
      PASSED = [200, 202, 400, 403, 409].freeze

      private

      def handle_edits(_req, id)
        session = @session_class.load(id, state_dir: default_state_dir)
        features = WorkerLink.live_features(id, state_dir: default_state_dir)
        if Array(features).include?(LLMContextBatch::List::FEATURE)
          status, answer = bridge_get(id, "edits")
          return json_response(200, answer) if status == 200 && answer.is_a?(Hash)
          unless status == 404
            return error_response(502, "bridge_error", "the session's worker didn't answer the list of edits " \
                                                       "(#{status || "no reply"})")
          end
        end

        source = working_set_source(features && bridge_get_json(id, "snapshot"), session)
        json_response(200, LLMContextBatch.list(source.messages, strategy: source.strategy, cwd: source.cwd).to_h)
      end

      def handle_edits_change(req, id)
        body = parse_json(request_body(req))
        return error_response(400, "invalid_json", "invalid JSON body") unless body.is_a?(Hash)
        if ArchiveStore.archived?(Session.session_dir(id, state_dir: default_state_dir))
          return error_response(409, "session_archived", "session #{id[0, 8]} is archived: unarchive it to edit it")
        end

        @manager.resume_session(id, state_dir: @state_dir)
        client_id = owner_sender(body)
        fields = body.slice("ops", "note", "dry_run")
        request = ->(client) { client.post_edits(fields, client_id: client_id) }
        client = live_bridge_client(id, within: @bridge_wait_timeout.to_f)
        relay(id, client, request, what: "the edit was not made", cant: "edit what the model is sent", woken: true) do |reply|
          json_response(reply.status, reply.json || {}) if PASSED.include?(reply.status)
        end
      rescue SessionManager::OwnedByTUI => e
        owned_by_tui(e)
      end
    end
  end
end
