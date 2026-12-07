# frozen_string_literal: true

require_relative "../redact"
require_relative "../web/key_guard"

module Samagotchi
  class Bridge
    # Core's text guard (docs/internals/audiences.md, The core stages): the
    # reply text an audience gets, whatever its projector made of it, before
    # the never-list and the gate. One per generation (AudiencePipeline),
    # called from the instance's thread. The reply text reaches it
    # unredacted (a projector's generation_chunk +text+, an assistant item's
    # +content+, a drawing's chunk +text+): a Redact before it would take a
    # private key's BEGIN line with the rest of its text (Redact::PRIVATE_KEY
    # runs to the text's end), and the block's second half, in the next text,
    # would then carry no BEGIN for anyone to see. It redacts what it lets go.
    #
    # The stream (#event): the reply's text by whole lines, so a secret the
    # model streams over two chunks is redacted as one (Redact sees the line),
    # and a private key block is withheld from its BEGIN line to its END line
    # (a block left open, to the turn's end: TURN_BOUNDARY). Its boundaries
    # are the owner's event's type, never the projector's output: a held line
    # goes out before the owner's FLUSH_BEFORE events, the key state resets at
    # the owner's turn boundaries, whatever the projector emits for them.
    #
    # Blind: where it cannot know whether the text is inside a private key
    # block (its BEGIN line may have streamed before it saw it), it withholds
    # every reply chunk until the next turn boundary, then watches again. It
    # starts blind (an instance attaches, or a poison's new generation, maybe
    # mid-turn), and goes blind at a snapshot or reset event. A feed that
    # holds the turn's turn_started is clear from there, as a live turn is.
    # The withheld text never goes out as events: the turn's settle (#items)
    # tells the reader. The rest of a line waits for its end, a boundary (a
    # tool call, the turn's end, the owner's question) or MAX_HELD characters
    # (then up to its last space). A cut never splits a secret: never inside
    # what Redact would redact in the held text, nor after a key word whose
    # value is still to come (Redact::OPEN_VALUE); past MAX_HELD * 4 with no
    # such space, the held text goes out redacted but its last unbroken run,
    # which with the rest of its line is one [redacted].
    #
    # A finished turn's items (#items) and drawings (#drawing): a private key
    # block withheld across the turn's texts (Web::KeyGuard: a block split
    # over two assistant items, or two chunks of a drawing, a tool row
    # between them), each turn's opening resetting it.
    class AudienceTextGuard
      MAX_HELD = 400
      CHUNK = "generation_chunk"
      # The owner's events before which the held text goes out.
      FLUSH_BEFORE = %w[tool_call_started turn_completed turn_canceled turn_failed question_requested continue_offered].freeze
      # The owner's events that stand for the session's state (a join's
      # snapshot, a reset): what streamed before them is unknown here, so the
      # guard goes blind.
      STATE_FRAMES = %w[snapshot reset].freeze
      # A turn's start and end: a private key block the reply left open is
      # withheld to here (fail closed within the turn), not to the stream's
      # end.
      TURN_BOUNDARY = %w[turn_started turn_completed turn_canceled turn_failed].freeze
      PEM_BEGIN = Web::KeyGuard::PEM_BEGIN
      PEM_END = Web::KeyGuard::PEM_END

      # @param viewer [#call] -> Redact::Viewer (the session's folder, the
      #   owner's secrets as of now)
      # @param blind [Boolean] start blind (an audience's guard always does;
      #   a spec of the line logic may start watching)
      def initialize(viewer:, blind: true)
        @viewer_source = viewer
        @viewer = nil
        @held = +""
        @held_iteration = nil
        @in_key = false
        # While a hard cut drops the rest of its line (#hard_cut): the last
        # of what it dropped, and whether that holds a key's BEGIN line.
        @dropped = nil
        @dropped_key = false
        @blind = blind
      end

      # @param owner [Hash] the owner's event the outputs were made from
      # @param outputs [Array<Hash>] the projector's events for it
      # @return [Array<Hash>] the outputs with their reply text guarded, a
      #   held line before them at a flush
      def event(owner, outputs)
        # Read on first use within this event (the owner's secrets: a stat
        # and more): an event with no reply text to let go reads none.
        @viewer = nil
        type = field(owner, :type).to_s
        if type == "generation_retrying" && field(owner, :restarted)
          # A voided step's text so far is void; a block it opened stays
          # open (fail closed).
          @held = +""
          @dropped = nil
        end
        go_blind if STATE_FRAMES.include?(type)
        boundary = TURN_BOUNDARY.include?(type)
        held = boundary || FLUSH_BEFORE.include?(type) ? flush : []
        shown = Array(outputs).flat_map { |out| chunk?(out) ? chunk(out) : [out] }
        @in_key = @dropped_key = @blind = false if boundary
        held + shown
      end

      # One finished turn's items: a private key block withheld across its
      # assistant items' content (a turn's opening resets it: a user item
      # with a turn id, not merged), every item redacted.
      # @param items [Array] a projector's #turn_items
      # @return [Array]
      def items(items)
        viewer = @viewer_source.call
        guard = Web::KeyGuard.new
        Array(items).map do |item|
          next Redact.deep(item, viewer) unless item.is_a?(Hash)

          guard.reset! if opens_turn?(item)
          if field(item, :role).to_s == "assistant"
            key = item.key?(:content) ? :content : "content"
            item = item.merge(key => guard.call(item[key].to_s))
          end
          Redact.deep(item, viewer)
        end
      end

      # A finished turn's drawing (a projector's #turn_drawing): each of its
      # values with +events+ has a private key block withheld across their
      # chunks (an empty chunk dropped; a turn boundary resets it), then all
      # of it redacted.
      # @return [Hash, Object] what it was given, guarded
      def drawing(drawing)
        return drawing unless drawing.is_a?(Hash)

        guarded = drawing.transform_values do |turn|
          key = turn.is_a?(Hash) && [:events, "events"].find { |k| turn[k].is_a?(Array) }
          key ? turn.merge(key => drawing_events(turn[key])) : turn
        end
        Redact.deep(guarded, @viewer_source.call)
      end

      # The guard's state as a value, never the text it holds: whether it is
      # blind, inside a key block (watched or behind a hard cut), holds part
      # of a line.
      def state = { blind: @blind, in_key: @in_key || @dropped_key, holding: !@held.empty? }

      private

      def field(hash, key) = hash.key?(key) ? hash[key] : hash[key.to_s]

      # The stream's viewer for the event at hand.
      def viewer = (@viewer ||= @viewer_source.call)

      def chunk?(out) = out.is_a?(Hash) && field(out, :type).to_s == CHUNK

      def text_key(out) = out.key?(:text) || !out.key?("text") ? :text : "text"

      # Whether +item+ opens a turn: the items' key-block state resets here.
      # A merged line goes into the turn it is merged into.
      def opens_turn?(item)
        field(item, :role).to_s == "user" && !field(item, :merged) && !field(item, :turn_id).to_s.empty?
      end

      def drawing_events(events)
        guard = Web::KeyGuard.new
        events.filter_map do |event|
          next event unless event.is_a?(Hash)

          type = field(event, :type).to_s
          if type == CHUNK
            guarded = guard.call(field(event, :text).to_s)
            next nil if guarded.empty?

            event = event.merge(text_key(event) => guarded)
          end
          guard.reset! if TURN_BOUNDARY.include?(type)
          event
        end
      end

      # Blind from here to the next turn boundary: the held line and a hard
      # cut's state go unsent (what streamed before is unknown).
      def go_blind
        @blind = true
        @held = +""
        @held_iteration = nil
        @dropped = nil
        @dropped_key = false
      end

      # A reply chunk: its text joins the held line; the whole lines go out.
      def chunk(out)
        return [] if @blind

        @held_iteration = field(out, :iteration)
        @held << undropped(field(out, :text).to_s)
        cut = safe_cut
        return hard_cut(out) if cut.nil? && @held.size > MAX_HELD * 4
        return [] unless cut

        text = @held[0..cut]
        @held = @held[(cut + 1)..]
        lines = lines_of(text)
        lines.empty? ? [] : [out.merge(text_key(out) => lines)]
      end

      # MAX_HELD * 4 held with no safe cut (one unbroken run, mostly): the
      # held text goes out redacted but for its last run, which with the rest
      # of its line is one MARK (fail closed: it may be a secret's start).
      def hard_cut(out)
        text = @held.sub(/\S*\z/, "")
        # A key word or a key's BEGIN line before that run goes with it.
        open = Redact::OPEN_VALUE.match(text[-80..] || text)
        text = text[0, text.size - open[0].size] if open
        @dropped = +""
        @dropped_key = false
        dropping = @held[text.size..]
        @held = +""
        @held << undropped(dropping)
        [out.merge(text_key(out) => "#{lines_of(text)}#{Redact::MARK}")]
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

      SPAN_PATTERNS = (Redact::PATTERNS - [Redact::PRIVATE_KEY] + Redact::VALUES).freeze

      # [from, to) of every match Redact would redact in +text+ (but a
      # private key's block: lines_of withholds it by its lines).
      def secret_spans(text)
        literals = viewer.secrets.map { |secret| Regexp.new(Regexp.escape(secret)) }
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

        [{ type: CHUNK.to_sym, text: text, **(@held_iteration ? { iteration: @held_iteration } : {}) }]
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
            out << Redact.text(run, viewer)
            run = +""
            @in_key = true
            out << "#{Redact::MARK}#{"\n" if line.end_with?("\n")}"
          else
            run << line
          end
        end
        out << Redact.text(run, viewer)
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
end
