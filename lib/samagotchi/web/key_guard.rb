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
    # The stream filter withholds a block it watches open (from its BEGIN
    # line); a guard is for the reads that don't watch it open: a
    # participant's stream that resumes from a cursor may start inside a
    # block whose BEGIN streamed before the cursor (the Bridge replays after
    # the cursor), and the show's per-event reads (the join's replay, a
    # finished turn's drawing) redact each event on its own, where a block
    # split over two text events reaches the participant in its second half
    # (no BEGIN line in it). The filter's own line logic stays its own; the
    # two shapes are shared (its PEM_BEGIN / PEM_END are these).
    class KeyGuard
      PEM_BEGIN = /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/
      PEM_END = /-----END [A-Z0-9 ]*PRIVATE KEY-----/

      def initialize(in_key: false)
        @in_key = in_key
      end

      # Whether a key block is open: the text so far ends inside one.
      def in_key? = @in_key

      # A turn's end: a block left open is withheld to here, not to the end
      # of the text (fail closed within the turn only).
      def reset!
        @in_key = false
      end

      # +text+ with every open block withheld: a BEGIN line that opens a
      # block comes out as +mark+ (its own line), the block's body and its
      # END line go missing, the text after the END line stays. Redaction
      # of what stays is the caller's. The state carries to the next call.
      def call(text, mark = Redact::MARK)
        out = +""
        text.each_line do |line|
          if @in_key
            @in_key = opens_key?(line) if PEM_END.match?(line)
          elsif opens_key?(line)
            out << mark
            out << "\n" if line.end_with?("\n")
            @in_key = true
          else
            out << line
          end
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
