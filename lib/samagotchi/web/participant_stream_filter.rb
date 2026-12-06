# frozen_string_literal: true

require "json"
require_relative "../participant_projector"

module Samagotchi
  module Web
    # A participant's stream (App#stream_filter): the Bridge's SSE bytes,
    # read in chunks that split frames anywhere, cut into whole frames, and
    # each frame's event given to the viewer's ParticipantProjector,
    # which owns what they see of it (the allowlist through ParticipantView,
    # the reply by whole lines, private key blocks withheld, blind to a turn
    # boundary, the re-read after a withheld turn). A frame whose event
    # gives nothing sends nothing; a comment (the Bridge's `: ping`) goes on
    # as a ping; a frame that doesn't parse is lost to the projector
    # (Projector#lost!: blind). Frames are written again from the
    # projector's events, never passed through as bytes: the input's own
    # event with the frame's `id:` (the Bridge's cursor) and the owner's
    # event_seq in its JSON where ParticipantView puts it, a flushed line and
    # the re-read (RESYNC) with no id.
    #
    # One per stream (it keeps the partial frame, its projector the partial
    # line, between chunks), called from the stream's one thread.
    class ParticipantStreamFilter
      # A partial frame longer than this is dropped (and the rest of it, up
      # to its end): a participant's stream never buffers without bound.
      MAX_FRAME_BYTES = 1_048_576
      FRAME_END = /\r?\n\r?\n/
      PING = ": ping\r\n\r\n"
      # An SSE id is the Bridge's `<seq>-<epoch>` (EventId) or a plain seq.
      EVENT_ID = /\A[0-9A-Za-z.-]{1,64}\z/
      # After a turn whose text a blind projector withheld: the page re-reads
      # (Projector::RESYNC as a frame).
      RESYNC = "event: reset\r\ndata: {\"type\":\"reset\"}\r\n\r\n"

      # @param own_enqueued [#call, nil] (enqueued_id) -> whether the viewer
      #   sent that turn, for one this stream didn't see queued
      # @param blind [Boolean] start blind (chi web's streams always do; a
      #   spec of the line logic may start watching)
      def initialize(viewer, own_enqueued: nil, blind: true)
        @projector = ParticipantProjector.new(viewer, own_enqueued: own_enqueued, blind: blind)
        @buffer = +""
        @skipping = false
      end

      # @param chunk [String] the Bridge's next read
      # @return [String] the frames to send ("" for none)
      def call(chunk)
        @buffer << chunk.to_s.b
        out = +""
        while (match = FRAME_END.match(@buffer))
          frame = @buffer[0, match.begin(0)]
          @buffer = @buffer[match.end(0)..]
          if @skipping
            @skipping = false
            next
          end
          out << rewrite(frame)
        end
        if @buffer.bytesize > MAX_FRAME_BYTES
          @buffer = +""
          @skipping = true
          @projector.lost!
        end
        out
      end

      private

      def rewrite(frame)
        text = frame.dup.force_encoding(Encoding::UTF_8)
        return lost unless text.valid_encoding?

        lines = text.split(/\r?\n/)
        return PING if lines.all? { |line| line.start_with?(":") }

        id = nil
        data = []
        lines.each do |line|
          if line.start_with?("id:") then id = line.delete_prefix("id:").strip
          elsif line.start_with?("data:") then data << line.delete_prefix("data:").delete_prefix(" ")
          end
        end
        event = parse(data.join("\n")) or return lost
        id = nil unless id && EVENT_ID.match?(id)
        @projector.project(event).sum("") { |out| frame(out.own ? id : nil, out.event, out.seq) }
      end

      def lost
        @projector.lost!
        ""
      end

      # An event's frame; +seq+ goes back into its JSON right after its type,
      # where ParticipantView put it.
      def frame(id, event, seq)
        event = { type: event[:type], event_seq: seq, **event.except(:type) } if seq
        lines = []
        lines << "id: #{id}" if id
        lines << "event: #{event[:type]}"
        lines << "data: #{JSON.generate(event)}"
        "#{lines.join("\r\n")}\r\n\r\n"
      end

      def parse(json)
        value = JSON.parse(json)
        value.is_a?(Hash) ? value : nil
      rescue JSON::ParserError
        nil
      end
    end
  end
end
