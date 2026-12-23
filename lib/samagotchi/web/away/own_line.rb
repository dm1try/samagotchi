# frozen_string_literal: true

require "time"
require_relative "../../log"
require_relative "../../message_time"
require_relative "../../session"
require_relative "../../session_messages"
require_relative "../../session_row"
require_relative "../../speaker"

module Samagotchi
  module Web
    class Away
      # The last line the owner wrote in a session, and when: what "You
      # wrote" says, and how a reply from a terminal is seen. Read from the
      # session's messages (last_prompt is every turn's, an agent's too),
      # kept until its file changes. A line saved without a sender counts as
      # the owner's.
      class OwnLine
        Line = Data.define(:text, :at)
        TEXT_MAX = 200
        # The sessions remembered: a list names a few.
        KEEP = 64

        def initialize(state_dir:)
          @state_dir = state_dir
          @mutex = Mutex.new
          @lines = {} # id → [the file's stamp, Line or nil]
        end

        # @return [Line, nil] nil without one, or a file that can't be read
        def of(id)
          path = Session.session_file(id, state_dir: @state_dir)
          stat = File.stat(path)
          stamp = [stat.ino, stat.mtime, stat.size]
          known = @mutex.synchronize { @lines[id] }
          return known.last if known&.first == stamp

          line = read(path)
          @mutex.synchronize do
            @lines.delete(id)
            @lines[id] = [stamp, line]
            @lines.shift while @lines.size > KEEP
          end
          line
        rescue StandardError => e
          Log.debug(:web, "away_line_unreadable", error: e.class.name)
          nil
        end

        private

        def read(path)
          # Newest first, converted one by one: the line is near the end.
          message = SessionMessages.read(path).grep(Hash).reverse_each.lazy.map { |entry| SessionMessages.symbolize(entry) }.find do |entry|
            Speaker.of(entry) == :owner && !Speaker.closed_sender?(entry[:client_id]) && !text_of(entry).empty?
          end
          message && Line.new(text: cut(text_of(message)), at: time(message[MessageTime::KEY]))
        end

        def text_of(message)
          content = message[:content]
          content = content.filter_map { |part| part["text"] if part.is_a?(Hash) }.join(" ") if content.is_a?(Array)
          SessionRow.one_line(content)
        end

        def cut(text) = text.length > TEXT_MAX ? "#{text[0, TEXT_MAX - 1].rstrip}…" : text

        def time(text)
          text.is_a?(String) ? Time.iso8601(text) : nil
        rescue ArgumentError
          nil
        end
      end
    end
  end
end
