# frozen_string_literal: true

require_relative "redact"
require_relative "web/participant_view"
require_relative "web/key_guard"

module Samagotchi
  # What one participant sees of the owner's events, as events (the
  # participant audience's projector; docs/internals/participants.md, What
  # a participant sees): pure (no I/O, no plugin), its state its own, one
  # per stream (later: per audience instance), called from one thread.
  #
  # #event takes the owner's next event (string keys from the stream's
  # JSON, or symbols) and returns the events the participant gets for it,
  # symbol-keyed, without the owner's event_seq (#state keeps the last as
  # +source_seq+). Each event is rebuilt by Web::ParticipantView.event (the
  # allowlist: named fields, Redact); on top of it the projector keeps:
  #
  # The reply's text by whole lines: a secret the model streams over two
  # chunks is redacted as one (Redact sees the line), and a private key
  # block is withheld from its BEGIN line to its END line (a block left
  # open, to the turn's end: TURN_BOUNDARY).
  #
  # Blind: where it cannot know whether the text is inside a private key
  # block (its BEGIN line may have streamed before it saw it), it withholds
  # every reply chunk until the next turn boundary, then watches again. It
  # starts blind (a stream joins from a cursor, or a replay that may begin
  # mid-turn), and goes blind at a snapshot or reset event and at an input
  # it lost unread (#lost!: oversized, not UTF-8, not JSON). A replay that
  # holds the turn's turn_started is clear from there, as a live turn is. A
  # turn whose text it withheld ends with a bare {type: :reset} after the
  # boundary event (RESYNC): the reader re-reads the turn (the page: the
  # show's guarded reads; later, #turn_items); the withheld text never goes
  # out as events. The rest of a line waits for its end, a boundary (a
  # tool call, the turn's end, the owner's question) or MAX_HELD characters
  # (then up to its last space). A cut never splits a secret: never inside
  # what Redact would redact in the held text, nor after a key word whose
  # value is still to come (Redact::OPEN_VALUE); past MAX_HELD * 4 with no
  # such space, the held text goes out redacted but its last unbroken run,
  # which with the rest of its line is one [redacted].
  #
  # #turn_items is one finished turn's conversation items (a blind turn's
  # answer, from its messages). The show's per-event reads (a join's
  # replay, a finished turn's drawing) are not this projector's yet: they
  # guard each event with Web::KeyGuard (no line holding), and their bytes
  # differ from the stream's.
  class ParticipantProjector
    # One output event with what chi web's frame cutter (P0's wire,
    # Web::ParticipantStreamFilter) writes beside it: +own+ whether it is
    # the input's own event (its frame keeps the input's id), and +seq+
    # the owner's event_seq the frame's JSON carried (ParticipantView's
    # place for it: right after the type), nil for none.
    Out = Data.define(:event, :own, :seq)

    MAX_HELD = 400
    # The events before which the held text goes out.
    FLUSH_BEFORE = %w[tool_call_started turn_completed turn_canceled turn_failed question_requested continue_offered].freeze
    # The events that stand for the session's state (a join's snapshot, a
    # reset): what streamed before them is unknown here, so the projector
    # goes blind (the event itself goes on, bare).
    STATE_FRAMES = %w[snapshot reset].freeze
    # A turn's start and end: a private key block the reply left open is
    # withheld to here (fail closed within the turn), not to the stream's
    # end.
    TURN_BOUNDARY = %w[turn_started turn_completed turn_canceled turn_failed].freeze
    PEM_BEGIN = Web::KeyGuard::PEM_BEGIN
    PEM_END = Web::KeyGuard::PEM_END
    # After a turn whose text a blind projector withheld: the reader re-reads.
    RESYNC = { type: :reset }.freeze

    # The enqueued ids of the viewer's own turns: those whose
    # :turn_enqueued this projector sent them as theirs, and any +known+
    # names (chi web's record of who sent a turn, ParticipantAccess#own_turn?).
    class OwnEnqueued
      MAX_IDS = 1000

      def initialize(known)
        @known = known
        @ids = []
      end

      def add(id)
        @ids << id
        @ids.shift while @ids.size > MAX_IDS
      end

      def include?(id) = @ids.include?(id) || (!@known.nil? && @known.call(id) == true)
    end

    # @param viewer [Redact::Viewer] whose view (their author, the
    #   session's folder, the owner's secrets)
    # @param own_enqueued [#call, nil] (enqueued_id) -> whether the viewer
    #   sent that turn, for one this projector didn't see queued
    # @param blind [Boolean] start blind (a stream joining from a cursor
    #   always does; a spec of the line logic may start watching)
    def initialize(viewer, own_enqueued: nil, blind: true)
      @viewer = viewer
      @own = OwnEnqueued.new(own_enqueued)
      @held = +""
      @held_iteration = nil
      @in_key = false
      # While a hard cut drops the rest of its line (#hard_cut): the last
      # of what it dropped, and whether that holds a key's BEGIN line.
      @dropped = nil
      @dropped_key = false
      @blind = blind
      # Whether a blind stretch withheld (or dropped) anything: RESYNC at
      # its end.
      @withheld = false
      @source_seq = nil
    end

    # @param event [Hash] the owner's next event
    # @return [Array<Hash>] what the participant gets for it, in order
    def event(event) = project(event).map(&:event)

    # #event's outputs with what the frame cutter writes beside each (Out).
    # @return [Array<Out>]
    def project(event)
      return [] unless event.is_a?(Hash)

      seq = Web::ParticipantView.field(event, :event_seq)
      @source_seq = seq if seq.is_a?(Integer)
      shown = Web::ParticipantView.event(event, @viewer, own_enqueued: @own) or return []
      @own.add(shown["enqueued_id"]) if shown["type"] == "turn_enqueued" && shown["enqueued_id"]
      return chunk(event, shown) if shown["type"] == "generation_chunk"

      if shown["type"] == "generation_retrying" && shown["restarted"]
        # A voided step that opened a key block keeps it open (fail closed),
        # so the restarted text may be withheld: the turn's end re-reads.
        @withheld = true if @in_key || @dropped_key
        @held = +""
        @dropped = nil
        return [own(shown)]
      end
      if STATE_FRAMES.include?(shown["type"])
        go_blind
        return [own(shown)]
      end

      boundary = TURN_BOUNDARY.include?(shown["type"])
      return [own(shown)] unless boundary || FLUSH_BEFORE.include?(shown["type"])

      out = flush
      return out + [own(shown)] unless boundary

      @in_key = @dropped_key = false
      resync = @withheld
      @blind = @withheld = false
      out + [own(shown)] + (resync ? [Out.new(RESYNC.dup, false, nil)] : [])
    end

    # An input lost unread (a frame over its size, not UTF-8, not JSON):
    # it may have been the turn's text, so blind to the next boundary and
    # the turn re-read at its end. Nothing to send for it.
    # @return [Array] none
    def lost!
      go_blind(dropped: true)
      []
    end

    # One finished turn's conversation items as the participant sees them
    # (Web::ParticipantView.messages over the turn's display messages: its
    # prompt, its replies with their tool rows; a private key block withheld
    # across the turn's assistant messages), symbol-keyed. A turn's opening
    # resets the key state there, so the turns' items one by one are the
    # whole conversation's.
    # @param messages [Array<Hash>] the turn's display messages
    #   (App#messages_for_display with parts: true)
    # @param automatic [#include?] ids of turns no person sent
    # @return [Array<Hash>]
    def turn_items(messages, automatic: [])
      Web::ParticipantView.messages(messages, @viewer, automatic: automatic).map { |item| symbolized(item) }
    end

    # The projector's state as a value, never the text it holds: whether it
    # is blind, inside a key block (watched or behind a hard cut), owes a
    # re-read at the next boundary, holds part of a line, and the last
    # owner event_seq it saw.
    def state
      { blind: @blind, in_key: @in_key || @dropped_key, withheld: @withheld, holding: !@held.empty?,
        source_seq: @source_seq }
    end

    private

    def own(shown) = out(shown, own: true)

    # +shown+ (ParticipantView's, string keys) as an output event:
    # symbol-keyed, its type a symbol, the owner's event_seq taken out.
    def out(shown, own:)
      seq = shown["event_seq"]
      Out.new(symbolized(shown.except("event_seq")), own, seq)
    end

    # Symbol keys all through; an event's own type a symbol too.
    def symbolized(value, top: true)
      case value
      when Hash
        value.to_h do |key, item|
          [key.to_sym, top && key.to_s == "type" ? item.to_s.to_sym : symbolized(item, top: false)]
        end
      when Array then value.map { |item| symbolized(item, top: false) }
      else value
      end
    end

    # Blind from here to the next turn boundary: the held line and a hard
    # cut's state go unsent (what streamed before is unknown, or the reader
    # re-reads at a reset). +dropped+: an input went unread, which may have
    # been the turn's text.
    def go_blind(dropped: false)
      @withheld = true if dropped || !@held.empty?
      @blind = true
      @held = +""
      @held_iteration = nil
      @dropped = nil
      @dropped_key = false
    end

    # A reply chunk: its text joins the held line; the whole lines go out.
    def chunk(event, shown)
      if @blind
        @withheld = true
        return []
      end

      @held_iteration = shown["iteration"]
      @held << undropped(Web::ParticipantView.field(event, :text).to_s)
      cut = safe_cut
      return hard_cut(shown) if cut.nil? && @held.size > MAX_HELD * 4
      return [] unless cut

      text = @held[0..cut]
      @held = @held[(cut + 1)..]
      lines = lines_of(text)
      lines.empty? ? [] : [own(shown.merge("text" => lines))]
    end

    # MAX_HELD * 4 held with no safe cut (one unbroken run, mostly): the
    # held text goes out redacted but for its last run, which with the rest
    # of its line is one MARK (fail closed: it may be a secret's start).
    def hard_cut(shown)
      text = @held.sub(/\S*\z/, "")
      # A key word or a key's BEGIN line before that run goes with it.
      open = Redact::OPEN_VALUE.match(text[-80..] || text)
      text = text[0, text.size - open[0].size] if open
      @dropped = +""
      @dropped_key = false
      dropping = @held[text.size..]
      @held = +""
      @held << undropped(dropping)
      [own(shown.merge("text" => "#{lines_of(text)}#{Redact::MARK}"))]
    end

    # The last newline (past MAX_HELD, the last space) the held text may
    # be cut after: not inside a secret Redact would match in it, and not
    # where a secret's value would follow. nil: hold on.
    def safe_cut
      spaces = (@held.size > MAX_HELD ? /\s/ : /\n/)
      spans = nil
      at = @held.size
      while (at = at.positive? && @held.rindex(spaces, at - 1))
        spans ||= secret_spans(@held)
        return at unless spans.any? { |from, to| from <= at && at < to } || open_value?(at)
      end
      nil
    end

    # Whether the held text up to +at+ (a cut's last character) ends where
    # a secret's value would go on.
    def open_value?(at)
      from = [at - 80, 0].max
      Redact::OPEN_VALUE.match?(@held[from..at])
    end

    SPAN_PATTERNS = (Redact::PATTERNS - [Redact::PRIVATE_KEY] +
                     Redact::VALUES).freeze

    # [from, to) of every match Redact would redact in +text+ (but a
    # private key's block: lines_of withholds it by its lines).
    def secret_spans(text)
      literals = @viewer.secrets.map { |secret| Regexp.new(Regexp.escape(secret)) }
      (literals + SPAN_PATTERNS).flat_map do |pattern|
        text.to_enum(:scan, pattern).map { Regexp.last_match.offset(0) }
      end
    end

    # +text+ without what a hard cut drops: the rest of its line. A
    # private key's BEGIN line in what it dropped (read through a window:
    # the line may be long) withholds its block still.
    def undropped(text)
      return text unless @dropped

      line_end = text.index("\n")
      window = @dropped + text[0, line_end || text.size]
      last_begin = window.rindex(PEM_BEGIN)
      last_end = window.rindex(PEM_END)
      @dropped_key = (last_begin || -1) > (last_end || -1) if last_begin || last_end
      @dropped = window[-DROPPED_WINDOW..] || window
      return "" unless line_end

      @in_key = true if @dropped_key
      @dropped = nil
      text[line_end..]
    end

    # Longer than a BEGIN or END line.
    DROPPED_WINDOW = 80

    # The held text as a chunk of its own (not the input's: no cursor),
    # before a boundary.
    def flush
      @dropped = nil
      return [] if @held.empty?

      text = lines_of(@held)
      @held = +""
      return [] if text.empty?

      [out({ "type" => "generation_chunk", "text" => text, **(@held_iteration ? { "iteration" => @held_iteration } : {}) },
           own: false)]
    end

    # +text+ redacted (each run of lines as one, so a secret over a line
    # break is redacted as one), a private key block's withheld whole.
    def lines_of(text)
      out = +""
      run = +""
      text.each_line do |line|
        if @in_key
          @in_key = opens_key?(line) if PEM_END.match?(line)
        elsif opens_key?(line)
          out << Redact.text(run, @viewer)
          run = +""
          @in_key = true
          out << "#{Redact::MARK}#{"\n" if line.end_with?("\n")}"
        else
          run << line
        end
      end
      out << Redact.text(run, @viewer)
    end

    # Whether +line+ leaves a private key block open: a BEGIN line with
    # no END after it (an END and the next BEGIN may share a line).
    def opens_key?(line)
      last_begin = line.rindex(PEM_BEGIN) or return false
      last_end = line.rindex(PEM_END)
      last_end.nil? || last_begin > last_end
    end
  end
end
