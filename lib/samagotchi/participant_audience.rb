# frozen_string_literal: true

require "json"
require_relative "bridge/audiences"
require_relative "participant_drawings"
require_relative "participant_fold"
require_relative "participant_projector"
require_relative "participant_turns"
require_relative "audience_view_store"
require_relative "redact"
require_relative "speaker"
require_relative "turn_origin"
require_relative "web/participant_view"

module Samagotchi
  # The participant audience (docs/internals/audiences.md, docs/internals/
  # participants.md "The participant audience (worker)"): each active
  # participant's own copy of the session from the worker's Bridge, one
  # instance per grant id. Its projector is ParticipantProjector over the
  # owner's events, its turns are read from their own messages
  # (ParticipantTurns, then ParticipantProjector#turn_items), its fold is
  # ParticipantFold, and its seed is what the session is doing as it
  # attaches (the running turn's start, the viewer's own queue, what it
  # waits for the owner on), through ParticipantView. Everything here runs
  # on the instance's thread (Bridge::Audience) behind its budget and
  # poison, or (the factories, #active) is a constructor or a stat-cached
  # read: nothing of it on the owner's turn thread or under the owner's
  # lock. The Worker registers it (Worker#audiences).
  module ParticipantAudience
    NAME = "participant"
    VERSION = 1
    # An opaque role (Web::Roles::BY_NAME's key); P1 resolves no privilege.
    ROLE = :participant
    # A grant id (Grants::ID_RE, not required here: it brings Grants).
    VIEWER_RE = /\Ap_[0-9a-f]{8}\z/
    # What the gate lets into its log: ParticipantView's events, never the
    # writer's frames.
    OUTPUTS = (Web::ParticipantView::EVENTS.keys - %w[snapshot reset]).freeze
    # The owner events its feed takes: its outputs' sources and the answer's
    # display (a settle owed to it).
    INTEREST = (OUTPUTS + %w[answer_display]).freeze

    module_function

    # @param watch [ParticipantsWatch] the worker's own (its #active ids)
    # @param cwd [String, nil] the session's folder
    # @param secrets [#call] -> [String] the owner's literals (chi web's token
    #   and loopback cookie)
    # @param session_dir [#call] -> the session's folder of files (its
    #   analytics' turn records; each viewer's view on disk,
    #   AudienceViewStore, written after the backfill and each settle)
    # @param first_turn_id [#call] -> a delegate child's first turn id, nil
    #   for any other session
    # @return [Bridge::Audiences::Registration]
    def registration(watch:, cwd:, secrets:, session_dir:, first_turn_id: -> {})
      Bridge::Audiences::Registration.new(
        name: NAME, version: VERSION, per_viewer: true, role: ROLE, interest: INTEREST, outputs: OUTPUTS,
        viewers: -> { watch.active.map { |row| row[:id] } },
        active: ->(viewer) { watch.active.any? { |row| row[:id] == viewer } },
        viewer_valid: ->(viewer) { VIEWER_RE.match?(viewer.to_s) },
        projector: ->(viewer) { Projector.new(viewer, cwd: cwd, secrets: secrets, session_dir: session_dir, first_turn_id: first_turn_id) },
        fold: -> { ParticipantFold.new },
        seed: ->(viewer, owner) { seed(viewer, owner, cwd: cwd, secrets: secrets) },
        secrets: secrets, persist: ->(viewer, items, drawings) { AudienceViewStore.write(session_dir.call, NAME, viewer, items: items, drawings: drawings) },
        holds_worker: true, cwd: cwd
      )
    end

    # The viewer's Redact::Viewer: their author, the session's folder, the
    # owner's secrets.
    def viewer(viewer_id, cwd:, secrets:)
      Redact::Viewer.new(author: Speaker.author_for(viewer_id), cwd: cwd, secrets: Array(secrets.call).compact)
    end

    # What the session is doing as an instance attaches, from the Bridge's
    # copy of its turn state (+owner+: current_turn, queued,
    # pending_question, continue_offer), as the participant may read it:
    # the running turn's start (ParticipantView.current_turn without its
    # text, tools or generation: the audience joins it blind), the viewer's
    # own queued entries (ParticipantView.queued_entry), what it waits for
    # the owner on (ParticipantView.waiting_kind, a Continue offer), and the
    # ids the projector needs (own_enqueued: the viewer's queued and running
    # turns; automatic: the running turn when no person sent it).
    # @return [Hash] symbol keys
    def seed(viewer_id, owner, cwd:, secrets:)
      owner = JSON.parse(JSON.generate(owner.is_a?(Hash) ? owner : {}))
      shown_viewer = viewer(viewer_id, cwd: cwd, secrets: secrets)
      turn = owner["current_turn"]
      queued = Array(owner["queued"])
      out = { status: turn.is_a?(Hash) ? "running" : "idle", waiting: waiting(owner, turn),
              queued: queued.filter_map { |entry| Web::ParticipantView.queued_entry(entry, shown_viewer) },
              own_enqueued: queued.filter_map { |entry| entry["enqueued_id"].to_s if shown_viewer.own?(entry["author"]) } }
      return symbolized(out) unless turn.is_a?(Hash)

      current = Web::ParticipantView.current_turn(turn, shown_viewer)&.except("text", "tools", "generation", "waiting_for_owner",
                                                                              "kind")
      out[:current_turn] = current
      origin = TurnOrigin.of(turn["origin"])
      out[:own_enqueued] << origin.enqueued_id.to_s if origin.enqueued_id && shown_viewer.own?(turn["author"] || origin.author)
      out[:automatic] = [turn["turn_id"].to_s] if current&.dig("automatic") && turn["turn_id"]
      symbolized(out)
    end

    def waiting(owner, turn)
      pending = turn.is_a?(Hash) ? turn["pending_question"] : owner["pending_question"]
      return Web::ParticipantView.waiting_kind(pending) if pending
      return Web::ParticipantView::WAITING_CONTINUE if owner["continue_offer"]

      nil
    end

    def symbolized(value)
      case value
      when Hash then value.to_h { |key, item| [key.to_sym, symbolized(item)] }
      when Array then value.map { |item| symbolized(item) }
      else value
      end
    end

    # The registration's projector: ParticipantProjector over the owner's
    # events, plus what the audience needs beside it. Built on the
    # registration's call (a route's or the tick's thread): a constructor
    # only; the projector and the secrets are read on first use (the
    # instance's thread).
    class Projector
      # @param viewer_id [String] the grant id
      def initialize(viewer_id, cwd:, secrets:, session_dir:, first_turn_id:)
        @viewer_id = viewer_id
        @cwd = cwd
        @secrets = secrets
        @session_dir = session_dir
        @first_turn_id = first_turn_id
        @automatic = []
        @own = []
        @records = nil
        @records_stamp = nil
      end

      # The participant's events for one owner event (ParticipantProjector
      # #event). A turn_started of the viewer's own turn carries its
      # enqueued id (the fold's queue lets it go), and a turn no person sent
      # is remembered as automatic (its prompt never read at its settle).
      def event(event)
        out = projector.event(event)
        return out unless Web::ParticipantView.field(event, :type).to_s == "turn_started"

        out.map do |shown|
          next shown unless shown[:type] == :turn_started

          remember_automatic(shown[:turn_id]) if shown[:automatic]
          enqueued_id = TurnOrigin.of(Web::ParticipantView.field(event, :origin)).enqueued_id
          shown[:mine] && enqueued_id ? shown.merge(enqueued_id: enqueued_id.to_s) : shown
        end
      end

      # One finished turn's items from its own saved messages.
      def turn_items(messages)
        shown = ParticipantTurns.display(messages, cwd: @cwd)
        projector.turn_items(shown, automatic: automatic_ids(messages))
      end

      # The finished turn +range+'s drawings (ParticipantDrawings) from the
      # session's drawing lines over +messages+ (all of them), its prompt
      # from its +items+. A backfill (the first read: every turn of one
      # messages list) reads the file whole and covers it once; a settle
      # after it reads only the lines appended since and covers its turn
      # (ParticipantDrawings::Reader).
      def turn_drawing(messages, range, items)
        reader = (@drawings ||= ParticipantDrawings::Reader.new(session_dir: @session_dir.call, cwd: @cwd))
        if @backfill&.first.equal?(messages)
          lines = @backfill.last
        elsif reader.read?
          @backfill = nil
          lines = reader.for_range(messages, range)
        else
          lines = reader.all(messages)
          @backfill = [messages, lines]
        end
        ParticipantDrawings.for_range(lines, range, items, viewer)
      end

      # The attach's seed (ParticipantAudience.seed, gated): the viewer's
      # queued and running turns' ids, the running turn when automatic.
      def seed(value)
        Array(value[:own_enqueued]).each { |id| @own << id.to_s }
        Array(value[:automatic]).each { |id| remember_automatic(id) }
      end

      private

      def projector
        @projector ||= ParticipantProjector.new(viewer, own_enqueued: ->(id) { @own.include?(id) })
      end

      # The secrets are read now: the token may rotate.
      def viewer = ParticipantAudience.viewer(@viewer_id, cwd: @cwd, secrets: @secrets)

      def remember_automatic(id)
        @automatic << id.to_s if id
        @automatic.shift while @automatic.size > 1000
      end

      def automatic_ids(messages)
        ParticipantTurns.automatic_ids(records, live: @automatic, first_turn_id: @first_turn_id.call, messages: messages)
      end

      # The analytics' turn records, read again when the file changes.
      def records
        dir = @session_dir.call.to_s
        stamp = begin
          stat = File.stat(AnalyticsFile.path(dir))
          [stat.mtime, stat.size]
        rescue SystemCallError
          nil
        end
        return @records if @records && stamp == @records_stamp

        @records_stamp = stamp
        @records = stamp ? ParticipantTurns.records(dir) : []
      end
    end
  end
end
