# frozen_string_literal: true

require_relative "away"

module Samagotchi
  module Web
    # "While you were away" over HTTP, mixed into App: POST /api/away, the
    # owner's (the sessions action). What a page tells of itself comes with
    # its presence report (PushRoutes#handle_push_presence), which answers
    # the same list. The rules are Away's; the fields of the answer are in
    # docs/internals/web-push.md (While you were away).
    module AwayRoutes
      ROUTES = [["POST", %r{\A/api/away\z}, :handle_away, :sessions]].freeze
      BODY_LIMIT = 1024

      private

      # {open: id} (that session was opened, or written to; touch: false when
      # the page did it for the owner, a Continue) or {close: true} → 200
      # {away: the list now, or null}; 503 when it wasn't kept (the file was
      # busy): the page says it again.
      def handle_away(req)
        body = parse_json(request_body(req, BODY_LIMIT))
        return invalid_away unless body.is_a?(Hash)

        id, close = body.values_at("open", "close")
        return json_response(200, { away: @away.close }) if close == true && !body.key?("open")
        return invalid_away unless id.is_a?(String) && id.valid_encoding? && !body.key?("close") &&
                                   [true, false].include?(body.fetch("touch", true))
        return session_not_found(id) unless @hub.nil? || @away.known?(id)

        json_response(200, { away: @away.open(id, touch: body.fetch("touch", true)) })
      rescue Away::Failed
        error_response(503, "away_failed", "couldn't keep it: say it again")
      end

      def invalid_away = error_response(400, "invalid_away", "give {open: id, touch?: true|false} or {close: true}")
    end
  end
end
