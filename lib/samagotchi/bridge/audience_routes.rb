# frozen_string_literal: true

require "uri"
require_relative "../degrade"
require_relative "../log"
require_relative "audiences"
require_relative "event_id"
require_relative "../events"

module Samagotchi
  class Bridge
    # The audience routes (docs/internals/audiences.md), mixed into
    # Bridge: GET /session/:id/audience/<name>/(stream|snapshot|turn),
    # matched before ROUTES (Bridge#handle_connection), and the counting a
    # stream shares with the owner's (#counting_stream). Uses the Bridge's
    # @audiences, @mutex, stream counters, #write_json, #own_session? and
    # #note_client_activity.
    module AudienceRoutes
      AUDIENCE_PATH = %r{\A/session/([^/]+)/audience/([a-z][a-z0-9_]*)/(stream|snapshot|turn)\z}

      # @return [Audiences] the audiences it serves
      attr_reader :audiences

      def audiences_changed! = write_sidecar

      # The worker's idle tick (Worker#idle_pass): detach the audiences'
      # instances whose viewer is no longer active (an ask attaches).
      # Nothing to do when none is registered.
      def audiences_tick
        @audiences.tick unless stopped? || @audiences.empty?
      end

      private

      # The registry, bound to this Bridge: the owner's log, the session's
      # messages as an audience reads them at a turn's end (the array
      # itself: they are replaced, never changed in place) and #stopped?.
      def bind_audiences(audiences)
        (audiences || Audiences.new).bind(event_log: @event_log, messages: -> { @engine.session&.messages },
                                          stopped: method(:stopped?), owner_turn: method(:audience_owner_turn),
                                          running_turn: method(:audience_running_turn))
      end

      # The running turn's owner events from the ring, its turn_started
      # first: what a first attach mid-turn feeds its instance before live
      # events (read under the owner's log's lock, Audience#start). [] when
      # no turn runs, or the ring no longer holds its start, or its last
      # turn_started is another turn's (the accumulator's running turn, an
      # id only: no copy under the lock), and the instance joins blind.
      def audience_running_turn
        running = @accumulator.running_turn_id or return []
        events = @ring.since_last { |data| data.is_a?(Hash) && data[:type].to_s == "turn_started" } or return []
        ends = Events::TURN_END.map(&:to_s)
        events = events.map { |entry| entry[:data] }
        return [] unless events.first[:turn_id] == running[:turn_id]

        events.any? { |event| ends.include?(event[:type].to_s) } ? [] : events
      end

      # The Bridge's copy of its turn state, for a registration's seed (read
      # on an audience instance's thread, never under the owner's log's
      # lock): the turn in progress, the queue, the question and the
      # Continue offer, as the owner's snapshot has them.
      def audience_owner_turn
        { current_turn: @accumulator.current_turn, queued: @accumulator.queued, pending_question: @question_desk.pending&.to_h,
          continue_offer: @accumulator.continue_offer }
      end

      # A stream counted while it is open: what the idle exit, a scratch
      # worker and a schedule's busy check read (#open_streams,
      # #streams_served, #open_streams_except, #open_streams_of), and client
      # activity as it ends.
      def counting_stream(client_id)
        @mutex.synchronize do
          @open_streams += 1
          @streams_served += 1
          @streams_by_client[client_id] += 1 if client_id
        end
        begin
          yield
        ensure
          @mutex.synchronize do
            @open_streams -= 1
            if client_id
              @streams_by_client[client_id] -= 1
              @streams_by_client.delete(client_id) unless @streams_by_client[client_id].positive?
            end
          end
          note_client_activity
        end
      end

      # An audience's routes (docs/internals/audiences.md):
      # GET /session/:id/audience/<name>/stream?viewer=…[&from_seq=<seq>-<epoch>]
      # (or Last-Event-ID), …/snapshot?viewer=…, …/turn?viewer=…&turn_id=….
      # The query is read strictly; anything this audience doesn't serve
      # (an unknown name or session, a viewer missing, invalid or not active,
      # a cursor that isn't <seq>-<epoch>, a turn sink without turn_id) is
      # 404 no_audience, and a failure 500 audience_error: never a detail.
      # ?raw= means nothing here. Only a holds_worker audience's requests
      # count as client activity and its streams as open streams.
      def serve_audience(io, method, match, headers, query)
        session_id, name, sink = match.captures
        params = audience_query(query)
        registration = @audiences.fetch(name)
        viewer = params && params["viewer"]
        unless method == "GET" && own_session?(session_id) && registration && registration.sinks.include?(sink.to_sym) &&
               audience_viewer?(registration, viewer)
          return write_json(io, 404, {}, NO_AUDIENCE)
        end

        note_client_activity if registration.holds_worker
        cursor = sink == "stream" ? audience_cursor(headers, params) : nil
        turn_id = sink == "turn" ? params["turn_id"].to_s : nil
        return write_json(io, 404, {}, NO_AUDIENCE) if cursor == :bad || turn_id&.empty?

        audience = @audiences.ask(name, viewer) or return write_json(io, 404, {}, NO_AUDIENCE)

        case sink
        when "stream" then serve_audience_stream(io, audience, cursor, registration.holds_worker)
        when "snapshot" then write_audience_json(io, audience.snapshot)
        else
          found = audience.turn(turn_id)
          found ? write_json(io, 200, {}, found) : write_json(io, 404, {}, { error: "unknown_turn" })
        end
      rescue Errno::EPIPE, Errno::ECONNRESET, IOError
        raise
      rescue StandardError => e
        Log.exception(:bridge, "audience_route_failed", e)
        write_json(io, 500, {}, { error: "audience_error" })
      end

      NO_AUDIENCE = { error: "no_audience" }.freeze
      # A stream's cursor on an audience route: its own <seq>-<epoch>, nothing else.
      AUDIENCE_CURSOR = EventId::WITH_EPOCH

      def serve_audience_stream(io, audience, cursor, holds_worker)
        serve = -> { audience.serve(io, cursor: cursor, heartbeat_interval: @heartbeat_interval, session_id: @session_id) }
        served = holds_worker ? counting_stream(nil, &serve) : serve.call
        write_json(io, 404, {}, NO_AUDIENCE) unless served
      end

      def write_audience_json(io, body)
        body ? write_json(io, 200, {}, body) : write_json(io, 404, {}, NO_AUDIENCE)
      end

      # The query as a Hash, nil when it doesn't parse or names a key twice.
      def audience_query(query)
        pairs = URI.decode_www_form(query.to_s)
        return nil unless pairs.all? { |key, value| key.valid_encoding? && value.valid_encoding? }
        return nil unless pairs.map(&:first).uniq.size == pairs.size

        pairs.to_h
      rescue ArgumentError
        nil
      end

      def audience_viewer?(registration, viewer)
        viewer.is_a?(String) && !viewer.empty? && registration.viewer_valid.call(viewer) == true
      rescue StandardError => e
        Degrade.note(:bridge, "audience_viewer_check_failed", e, audience: registration.name)
        false
      end

      # The Last-Event-ID header, else ?from_seq=: nil for none, :bad for one
      # that isn't <seq>-<epoch> (a plain seq means nothing in an audience's
      # log: it would replay against the wrong one).
      def audience_cursor(headers, params)
        cursor = headers["last-event-id"]
        cursor = params["from_seq"] if cursor.nil? || cursor.empty?
        return nil if cursor.nil?

        AUDIENCE_CURSOR.match?(cursor) ? cursor : :bad
      end
    end
  end
end
