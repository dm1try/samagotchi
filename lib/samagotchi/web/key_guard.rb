# frozen_string_literal: true

require_relative "../redact"

module Samagotchi
  module Web
    # A private key block's open state across texts: a BEGIN line with no
    # END after it opens a block, the block's lines (the base64 body) and
    # its END line are withheld, and the state carries from one text to the
    # next, so a block streamed over chunks, replayed events or reads stays
    # withheld as one.
    #
    # ParticipantProjector withholds a block it watches open (from its BEGIN
    # line), and withholds all reply text where it cannot watch (blind, to
    # the turn's boundary). The guard is for the reads that cannot
    # watch a block open: the show's per-event reads (the join's replay, a
    # finished turn's drawing) redact each event on its own, where a block
    # split over two text events reaches the participant in its second half
    # (no BEGIN line in it), and a single-text read (a wait or ask reply)
    # that holds an END line with no BEGIN before it cannot see the block's
    # start either. The projector's own line logic stays its own; the two shapes
    # are shared (its PEM_BEGIN / PEM_END are these).
    class KeyGuard
      # A PGP block's header is "PGP PRIVATE KEY BLOCK", so the type allows an
      # optional " BLOCK" after "PRIVATE KEY" (Redact::PRIVATE_KEY too).
      PEM_BEGIN = /-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----/
      PEM_END = /-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----/

      def initialize
        @in_key = false
        # The last text's unfinished last line (already sent): the next
        # text's first line is judged joined to it, so a BEGIN or END line
        # split over two texts (a card or a thinking part between them
        # starts a new text part) is still seen as the line it is.
        @partial = +""
      end

      # Longer than any BEGIN or END line: what of an unfinished line is kept.
      PARTIAL_WINDOW = 200

      # +text+ with the head of every orphan private key block withheld: an
      # END line whose BEGIN is not in +text+ (the block opened in a text this
      # read never saw — a reply split across messages or steps, so only its
      # second half is here). Everything from the start of the text (or the
      # previous block) through such an END line goes as one [redacted]; the
      # text after it stands. A block whole in +text+ is left to Redact. Fail
      # closed for a read that sees one text and cannot see a block's BEGIN.
      def self.withhold_orphan_heads(text)
        out = +""
        rest = text.to_s
        loop do
          found = rest.match(PEM_END)
          break unless found

          if rest[0, found.begin(0)].match?(PEM_BEGIN)
            # A BEGIN before this END: the block is whole in +rest+, keep it
            # up to and including the END line and go on after.
            out << rest[0, found.end(0)]
            rest = rest[found.end(0)..]
          else
            # An orphan END: withhold from the start of +rest+ through the END
            # line (its body may be the key material), and go on after.
            line_end = rest.index("\n", found.begin(0))
            out << Redact::MARK
            out << "\n" if line_end
            rest = rest[(line_end ? line_end + 1 : rest.size)..]
          end
        end
        out << rest
        out
      end

      # A turn's end: a block left open is withheld to here, not to the end
      # of the text (fail closed within the turn only).
      def reset!
        @in_key = false
        @partial = +""
      end

      # +text+ with every open block withheld: a BEGIN line that opens a
      # block comes out as +mark+ (its own line), the block's body and its
      # END line go missing, the text after the END line stays. Redaction
      # of what stays is the caller's. The state carries to the next call,
      # with the last text's unfinished line (@partial): a BEGIN line cut
      # over two texts opens its block at its second half (the first half,
      # a header fragment, went out with its text).
      def call(text, mark = Redact::MARK)
        out = +""
        text.each_line do |line|
          whole = @partial + line
          if @in_key
            @in_key = opens_key?(whole) if PEM_END.match?(whole)
          elsif opens_key?(whole)
            out << mark
            out << "\n" if line.end_with?("\n")
            @in_key = true
          else
            out << line
          end
          @partial = line.end_with?("\n") ? +"" : (whole[-PARTIAL_WINDOW..] || whole)
        end
        out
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
