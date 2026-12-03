# frozen_string_literal: true

require_relative "../session_access"
require_relative "../log"

module Samagotchi
  module SessionAccess
    # SessionAccess::Remote's side of chi sessions stop: the twins of
    # Local#stop and Local#waiting_schedules (the line about a schedule the
    # stop leaves waiting). Uses the Remote's request, session_path and
    # raise_refusal.
    module RemoteStop
      # chi web stops it and waits up to +wait+ seconds (capped there at
      # SessionManager::STOP_WAIT; a chi web before the field waits its
      # Web::App::STOP_WAIT_SECONDS).
      # @return [Boolean] whether the worker had released it by then, as
      #   chi web's released says (absent: true)
      def stop(id, wait:)
        reply = request(:post, "#{session_path(id)}/stop", body: { wait: wait })
        raise_refusal(reply) unless reply.status == 200

        reply.json["released"] != false
      end

      # The schedules a stop of +id+ leaves waiting, as chi web's holds route
      # answers them (its +schedules+, Schedules.waiting_on): [{id:, title:}].
      # Read before the stop (after it chi web would ask a worker that is
      # leaving). A chi web from before the key answers none; any failure
      # (RemoteTooOld, an access error, a dead server) is none too: this read
      # never fails or hides a stop.
      # @return [Array<Hash>]
      def waiting_schedules(id)
        reply = request(:get, "#{session_path(id)}/holds")
        list = reply.status == 200 && reply.json.is_a?(Hash) ? reply.json["schedules"] : nil
        Array(list).filter_map do |item|
          { id: item["id"].to_s, title: item["title"]&.to_s } if item.is_a?(Hash) && item["id"]
        end
      rescue StandardError => e
        Log.warn(:http, "schedules_waiting_unreadable", sid: id, error: e.class.name, msg: e.message)
        []
      end
    end
  end
end
