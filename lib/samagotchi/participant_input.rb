# frozen_string_literal: true

require "json"
require_relative "participant_drawings"
require_relative "participant_turns"
require_relative "redact"
require_relative "speaker"
require_relative "turn_origin"
require_relative "web/participant_view"

module Samagotchi
  # Core's input filter for the participant audience (docs/internals/
  # audiences.md, The core stages): what its projector is given in place of
  # the owner's events, a finished turn's messages and drawing lines, and
  # the turn state at an attach, each through Web::ParticipantView's
  # allowlist (an automatic turn's prompt, others' queued prompts, a
  # non-person's input, thinking and markup, a failure's text, a question's
  # internals, tool arguments and output, the working set's memories and
  # URLs: none of them passes). The reply's text goes on as it came, for
  # core's text guard after the projector (Bridge::AudienceTextGuard).
  #
  # Its state is what the filtering needs: the viewer's own enqueued ids (a
  # turn_dequeued names no author), the turns no person sent (their prompt
  # never shown), the analytics' turn records and the drawing lines read so
  # far. One per generation (Bridge::AudiencePipeline), built on the
  # registration's call (a route's or the tick's thread: a constructor
  # only); everything else on the instance's thread.
  class ParticipantInput
    # The enqueued ids of the viewer's own turns: those whose turn_enqueued
    # it passed as theirs, and those the attach's turn state named.
    class OwnEnqueued
      MAX_IDS = 1000

      def initialize = @ids = []

      def add(id)
        @ids << id.to_s
        @ids.shift while @ids.size > MAX_IDS
      end

      def include?(id) = @ids.include?(id)
    end

    # The viewer's Redact::Viewer: their author, the session's folder, the
    # owner's secrets (read now: the token may rotate).
    def self.viewer(viewer_id, cwd:, secrets:)
      Redact::Viewer.new(author: Speaker.author_for(viewer_id), cwd: cwd, secrets: Array(secrets.call).compact)
    end

    # What the session is doing as an instance attaches, from the Bridge's
    # copy of its turn state (+owner+: current_turn, queued,
    # pending_question, continue_offer), as the participant may read it:
    # the running turn's start (ParticipantView.current_turn without its
    # text, tools or generation: the audience joins it blind), the viewer's
    # own queued entries (ParticipantView.queued_entry), what it waits for
    # the owner on (ParticipantView.waiting_kind, a Continue offer), and the
    # ids the filter needs (own_enqueued: the viewer's queued and running
    # turns; automatic: the running turn when no person sent it).
    # @return [Hash] symbol keys
    def self.seed(shown_viewer, owner)
      owner = JSON.parse(JSON.generate(owner.is_a?(Hash) ? owner : {}))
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

    def self.waiting(owner, turn)
      pending = turn.is_a?(Hash) ? turn["pending_question"] : owner["pending_question"]
      return Web::ParticipantView.waiting_kind(pending) if pending
      return Web::ParticipantView::WAITING_CONTINUE if owner["continue_offer"]

      nil
    end

    def self.symbolized(value)
      case value
      when Hash then value.to_h { |key, item| [key.to_sym, symbolized(item)] }
      when Array then value.map { |item| symbolized(item) }
      else value
      end
    end

    # @param viewer [#call] -> the participant's Redact::Viewer (.viewer:
    #   read again for each turn, as the token may rotate)
    # @param cwd [String, nil] the session's folder
    # @param session_dir [#call] -> the session's folder of files (its
    #   analytics' turn records, its drawing lines)
    # @param first_turn_id [#call] -> a delegate child's first turn id, nil
    #   for any other session
    def initialize(viewer:, cwd:, session_dir:, first_turn_id: -> {})
      @viewer = viewer
      @cwd = cwd
      @session_dir = session_dir
      @first_turn_id = first_turn_id
      @own = OwnEnqueued.new
      @automatic = []
      @records = nil
      @records_stamp = nil
    end

    # One owner event as the participant may read it (ParticipantView.event:
    # string keys, the owner's event_seq kept), nil when it isn't theirs. A
    # turn_started of the viewer's own turn carries its enqueued id (the
    # fold's queue lets it go); a turn no person sent is remembered as
    # automatic (its prompt never read at its settle).
    def event(event)
      return nil unless event.is_a?(Hash)

      shown = Web::ParticipantView.event(event, event_viewer, own_enqueued: @own) or return nil
      @own.add(shown["enqueued_id"]) if shown["type"] == "turn_enqueued" && shown["enqueued_id"]
      return shown unless shown["type"] == "turn_started"

      remember_automatic(shown["turn_id"]) if shown["automatic"]
      enqueued_id = TurnOrigin.of(Web::ParticipantView.field(event, :origin)).enqueued_id
      shown["mine"] && enqueued_id ? shown.merge("enqueued_id" => enqueued_id.to_s) : shown
    end

    # One finished turn's conversation items from its own saved messages
    # (ParticipantTurns.display, then ParticipantView.messages with the turns
    # no person sent), string keys.
    def turn_items(messages)
      items(ParticipantTurns.display(messages, cwd: @cwd), automatic: automatic_ids(messages))
    end

    # The conversation items of display messages (ParticipantView.messages).
    def items(shown, automatic: [])
      Web::ParticipantView.messages(shown, viewer, automatic: automatic)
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

    # The attach's turn state (+owner+) as the participant may read it
    # (ParticipantInput.seed); the viewer's queued and running turns' ids
    # and the running turn when automatic are remembered.
    def seed(owner)
      value = ParticipantInput.seed(viewer, owner)
      Array(value[:own_enqueued]).each { |id| @own.add(id) }
      Array(value[:automatic]).each { |id| remember_automatic(id) }
      value
    end

    private

    # The events' viewer, built at the first event.
    def event_viewer = (@event_viewer ||= viewer)

    def viewer = @viewer.call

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
