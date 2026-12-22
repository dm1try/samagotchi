# frozen_string_literal: true

require_relative "../running_now"
require_relative "request_body"

module Samagotchi
  module Web
    # Running now for the page (docs/internals/bridge.md, Running now), mixed
    # into App (#relay, #worker_link). Owner-only: the action is
    # :session_controls.
    #
    # - GET /api/sessions/:id/running: a live worker's own answer
    #   (Bridge::RunningRoute), as it is and with no session file read (an
    #   open list asks every 2 s). With no worker, the tasks it left running,
    #   from disk (RunningNow.saved, live: false): a read starts no worker.
    #   What can't be known is an error, never an empty list: 501 an older
    #   worker, 502 it failed, 504 no answer in time, 503 it just went, or
    #   something chi web can't ask holds the session (a worker that starts,
    #   leaves or runs a newer chi, a one-turn chi).
    # - POST /api/sessions/:id/running/stop {id}: only a live worker stops
    #   anything; its 202, 400 and 409 go through, with none 503 not_live.
    module RunningRoutes
      ROUTES = [
        ["GET", %r{\A/api/sessions/([^/]+)/running\z}, :handle_running, :session_controls, :session],
        ["POST", %r{\A/api/sessions/([^/]+)/running/stop\z}, :handle_running_stop, :session_controls, :session]
      ].freeze
      # The worker's answers to a stop that are passed on as they are.
      STOP_ANSWERS = [202, 400, 409].freeze
      private_constant :STOP_ANSWERS

      def handle_running(_req, id)
        link = worker_link(id)
        return saved_running(id) unless link.live? || link.owner

        request = ->(client) { client.get_response("running") }
        relay(id, link_client(id, link), request, what: "what is running was not read", cant: "list what is running") do |reply|
          json_response(200, reply.json) if reply.status == 200 && reply.json
        end
      end

      def handle_running_stop(req, id)
        parsed = parse_json(request_body(req))
        row_id = parsed["id"] if parsed.is_a?(Hash)
        request = ->(client) { client.stop_running(row_id) }
        relay(id, bridge_client(id), request, what: "it was not stopped", cant: "stop what is running") do |reply|
          json_response(reply.status, reply.json) if STOP_ANSWERS.include?(reply.status) && reply.json
        end
      end

      private

      def saved_running(id)
        session = @session_class.load(id, state_dir: default_state_dir)
        json_response(200, { session_id: session.id, live: false, **RunningNow.saved(session) })
      end
    end
  end
end
