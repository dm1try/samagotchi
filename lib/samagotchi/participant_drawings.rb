# frozen_string_literal: true

require "json"
require_relative "degrade"
require_relative "participant_turns"

module Samagotchi
  # A participant's finished-turn drawings, made in the worker by the
  # participant audience's projector (ParticipantAudience, docs/internals/
  # audiences.md): what chi web drew from the session's files before, now
  # the audience's, so chi web reads no owner file for a participant. The
  # session's drawing lines (Bridge::TurnDrawings.cover over the file's
  # lines and the messages as a participant may read them, no timing
  # records, no cards), each unfolded into its events
  # (TurnAccumulator.replay_events without cards) through
  # ParticipantView.event, a private key block withheld across a turn's
  # text parts (KeyGuard), its start's prompt the turn's own items' and its
  # end through ParticipantView.drawing_end. Runs on an audience
  # instance's thread only; its Bridge and web parts are required on first
  # use (the worker loads them with a participant audience attached).
  module ParticipantDrawings
    # The events at which a key block left open is withheld to the end
    # (KeyGuard#reset!), as ParticipantProjector withholds at a turn boundary.
    TURN_BOUNDARY = %w[turn_started turn_completed turn_canceled turn_failed].freeze

    module_function

    # The session's drawing lines for one audience instance (its
    # projector's): a backfill reads the whole file once (#all), each settle
    # after it only what was appended since (#for_range: its turn's line,
    # read from the offset the last read ended at) and covers only its
    # turn. Nothing parsed is kept but the last few lines (a turn that
    # ended between the attach and the backfill's read has its line among
    # them). A file that can't be read gives no lines (every turn made from
    # its messages); a cover that fails gives none (plain rows).
    class Reader
      # The lines a settle looks at besides the new ones.
      RECENT = 4

      # @param session_dir [String] the session's folder
      def initialize(session_dir:, cwd:)
        ParticipantDrawings.load_parts
        @dir = session_dir.to_s
        @cwd = cwd
        @offset = nil
        @recent = []
      end

      # Whether the file was read once (a backfill's, or a first settle's).
      def read? = !@offset.nil?

      # Every finished turn's lines of +messages+ (all of them: the lines
      # name their indices).
      # @return [Array<Bridge::TurnDrawings::Line>]
      def all(messages)
        @offset = 0
        lines = read_new
        @recent = lines.last(RECENT)
        Degrade.call(:bridge, "participant_drawings_uncovered", fallback: []) do
          Bridge::TurnDrawings.cover(lines, ParticipantTurns.visible(messages), timing: {}, entries: [], session_id: session_id,
                                                                                cwd: @cwd)
        end
      end

      # The lines of the turn +range+ of +messages+: the lines appended
      # since the last read and the last few before, covered over that turn
      # only (its messages and those lines' ends made visible).
      # @return [Array<Bridge::TurnDrawings::Line>]
      def for_range(messages, range)
        return all(messages) unless read?

        candidates = @recent + read_new
        @recent = candidates.last(RECENT)
        near = candidates.select { |line| line.from < range.to && range.from < line.to }
        Degrade.call(:bridge, "participant_drawings_uncovered", fallback: []) do
          Bridge::TurnDrawings.cover_range(near, window(messages, range, near), range, session_id: session_id, cwd: @cwd)
        end
      end

      private

      def session_id = File.basename(@dir)

      # The lines appended since the last read (complete lines only: a torn
      # last one is read again next time); from the start when the file
      # shrank (written again).
      def read_new
        File.open(File.join(@dir, Bridge::TurnDrawings::FILE), "rb") do |file|
          size = file.size
          @offset = 0 if size < @offset
          chunk = size > @offset ? file.pread(size - @offset, @offset) : +""
          cut = chunk.rindex("\n")
          complete = cut ? chunk.byteslice(0, cut + 1) : +""
          @offset += complete.bytesize
          Bridge::TurnDrawings.parse(complete)
        end
      rescue SystemCallError, IOError => e
        Degrade.note(:bridge, "participant_drawings_unreadable", e) unless e.is_a?(Errno::ENOENT)
        []
      end

      # +messages+ with the part a turn's cover reads made visible
      # (ParticipantTurns.visible): the range, its opening and the lines'.
      def window(messages, range, near)
        lo = [range.from, range.opening, *near.map(&:from)].compact.min
        list = Array(messages).dup
        hi = [range.to, *near.map(&:to)].max.clamp(0, list.size)
        list[lo...hi] = ParticipantTurns.visible(list[lo...hi] || [])
        list
      end
    end

    # The drawings of the lines within +range+ (a TurnRanges range: a
    # Continue's steps are in their turn's), by each line's turn id.
    # @param items [Array<Hash>] the turn's items (gated): its prompt
    # @param viewer [Redact::Viewer] the participant
    # @return [Hash{String => Hash}] {turn_id => {events:, end:}}
    def for_range(lines, range, items, viewer)
      load_parts
      prompts = prompts(items)
      lines.select { |line| line.from < range.to && range.from < line.to }.to_h do |line|
        [line.turn_id, drawing(line, prompts[line.turn_id.to_s], viewer)]
      end
    end

    # One line's drawing: its events as the participant may read them, its
    # start's prompt +prompt+ (nil: an automatic turn's, none), its end
    # filtered.
    def drawing(line, prompt, viewer)
      turn = Bridge::TurnAccumulator.from_wire(line.drawing)
      events = events(Bridge::TurnAccumulator.replay_events(turn, cards: false), viewer)
      { events: events.map { |event| Web::ParticipantView.drawing_start(event, prompt) },
        end: Web::ParticipantView.drawing_end(line.end || {}, line.turn_id) }
    end

    # Each event through ParticipantView.event (a dropped one left out), a
    # private key block withheld across them: each event is redacted on its
    # own, and a block split over two text events (a tool row or a notice
    # between them) would otherwise show in its second half, which carries
    # no BEGIN line. A turn's boundary closes any block left open.
    def events(events, viewer)
      guard = Web::KeyGuard.new
      Array(events).filter_map do |event|
        event = JSON.parse(JSON.generate(event))
        if event["type"] == "generation_chunk"
          guarded = guard.call(event["text"].to_s)
          next nil if guarded.empty?

          event = event.merge("text" => guarded)
        end
        guard.reset! if TURN_BOUNDARY.include?(event["type"].to_s)
        Web::ParticipantView.event(event, viewer)
      end
    end

    # The person's prompt of each turn in +items+ (no automatic turn's, no
    # merged line), by turn id.
    def prompts(items)
      Array(items).each_with_object({}) do |item, by_turn|
        next unless item.is_a?(Hash)

        role, turn_id, automatic, merged, content = %i[role turn_id automatic merged content].map { |key| field(item, key) }
        next unless role.to_s == "user" && turn_id && !automatic && !merged

        by_turn[turn_id.to_s] = content
      end
    end

    def field(hash, key) = hash.key?(key) ? hash[key] : hash[key.to_s]

    # The Bridge and web parts, on first use.
    def load_parts
      return if defined?(@loaded)

      require_relative "bridge/turn_drawings"
      require_relative "bridge/turn_ranges"
      require_relative "bridge/turn_accumulator"
      require_relative "web/key_guard"
      require_relative "web/participant_view"
      @loaded = true
    end
  end
end
