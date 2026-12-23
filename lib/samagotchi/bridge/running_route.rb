# frozen_string_literal: true

require_relative "../running_now"

module Samagotchi
  class Bridge
    # Running now over HTTP (docs/internals/bridge.md, Running now): what the
    # session is doing, and one stop for every kind of row. Owner-only (chi
    # web's rows are :session_controls). Mixed into Bridge (#parse_json,
    # #fetched, @session_id).
    module RunningRoute
      # What a client checks for in the sidecar.
      FEATURE = "running_now"

      # @return [RunningNow] the /running command's too (Worker)
      attr_reader :running_now

      private

      # GET /session/:id/running: 200 {session_id, live: true, jobs,
      # services, other_threads} (RunningNow#list), or 500 when nobody knows what runs,
      # never an empty list for that. An open list asks every 2 s: it is no
      # client's activity (#handle_connection), logs nothing and takes no
      # event lock.
      def handle_running(_session_id, _body = nil)
        [{}, 200, { session_id: @session_id, live: true, **@running_now.list }]
      rescue RunningNow::Unreadable => e
        # Its source's failure is logged where it was read.
        [{}, 500, { error: "bridge_error", detail: e.message }]
      end

      # POST /session/:id/running/stop {id: a row's}: 202 stop_requested (a
      # task: once it is gone), 409 not_running (it ended meanwhile) or
      # not_stoppable, 400 without an id, 500 when the stop failed.
      def handle_running_stop(_session_id, body)
        parsed = parse_json(body)
        id = fetched(parsed, "id") if parsed.is_a?(Hash)
        unless id.is_a?(String) && !id.strip.empty?
          return [{ "Allow" => "POST" }, 400, { error: "missing_fields", detail: "id required" }]
        end

        result = @running_now.stop(id)
        case result.outcome
        when :requested then [{}, 202, { status: "stop_requested", id: id }]
        when :failed then [{}, 500, { error: "bridge_error", detail: result.error }]
        else [{}, 409, { error: result.outcome.to_s, id: id }]
        end
      end
    end
  end
end
