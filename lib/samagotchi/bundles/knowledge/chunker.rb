# frozen_string_literal: true

# The knowledge bundle's chunker (manifest.yml plugin: parts:): a text as
# chunks of at most MAX chars, cut on line boundaries; a markdown heading
# starts a new one (not in a code or config file, where `# ` is a
# comment), and each chunk's title is the file's name and the nearest
# heading above it.
class Plugin
  module Chunker
    MAX = 1500
    HEADING = /\A\#{1,6}\s+(\S.*)\z/
    # Files whose `# ` lines are comments, not headings.
    NO_HEADINGS = %w[.txt .rb .py .sh .yml .yaml .toml .rs .go .js .ts .c .h .java .kt .swift .sql .css .html .json].freeze

    module_function

    # Valid UTF-8 (bad bytes dropped), or nil for a binary text (a NUL in
    # its first 8 KB).
    def clean(text)
      text = text.to_s
      return nil if text.byteslice(0, 8192).to_s.include?("\0")

      text.dup.force_encoding(Encoding::UTF_8).scrub("")
    end

    # @return [Array<Hash>] {title:, body:, line:} (line: the chunk's first, from 1)
    def chunks(text, name:)
      headings = !NO_HEADINGS.include?(File.extname(name.to_s).downcase)
      chunks = []
      heading = nil
      body = +""
      start = 1
      flush = lambda do
        chunks << { title: [name, heading].compact.join(" · "), body: body.strip, line: start } unless body.strip.empty?
        body = +""
      end
      text.each_line.with_index(1) do |line, number|
        if headings && (match = line.chomp.match(HEADING))
          flush.call
          heading = match[1].strip
        end
        pieces(line).each do |piece|
          flush.call if body.length + piece.length > MAX
          start = number if body.empty?
          body << piece
        end
      end
      flush.call
      chunks
    end

    # A line longer than MAX as pieces of at most MAX.
    def pieces(line) = line.length > MAX ? line.scan(/.{1,#{MAX}}/m) : [line]
  end
end
