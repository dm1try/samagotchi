# frozen_string_literal: true

require "rqrcode_core"

module Samagotchi
  module Web
    # A QR code for the terminal: two module rows per line, black on white
    # whatever the terminal's theme. The background carries the top module
    # because some terminals leave a gap above font-drawn block glyphs.
    module QR
      # Modules of white around the code. The standard asks for 4; the
      # white background makes 2 enough for a phone at a screen.
      QUIET = 2
      RESET = "\e[0m"

      module_function

      # @return [Array<String>] the lines, colors included
      def lines(text, quiet: QUIET, color: true)
        rows = matrix(text, quiet: quiet)
        rows << Array.new(rows.first.size, false) if rows.size.odd?
        rows.each_slice(2).map do |top, bottom|
          next colored_line(top, bottom) if color

          top.zip(bottom).map do |t, b|
            if t
              b ? "█" : "▀"
            else
              (b ? "▄" : " ")
            end
          end.join
        end
      end

      def colored_line(top, bottom)
        fg = bg = nil
        line = top.zip(bottom).map do |t, b|
          codes = []
          new_bg = t ? 40 : 107
          codes << (bg = new_bg) if bg != new_bg
          if t != b
            new_fg = b ? 30 : 97
            codes << (fg = new_fg) if fg != new_fg
          end
          "#{"\e[#{codes.join(";")}m" unless codes.empty?}#{t == b ? " " : "▄"}"
        end.join
        "#{line}#{RESET}"
      end
      private_class_method :colored_line

      # The code as an SVG (the web's Invite dialog): one path of dark
      # modules on white, whatever the page's theme, so a camera reads it.
      # @return [String]
      def svg(text, quiet: QUIET)
        rows = matrix(text, quiet: quiet)
        size = rows.size
        dark = rows.each_with_index.flat_map do |row, y|
          row.each_index.select { |x| row[x] }.map { |x| "M#{x} #{y}h1v1h-1z" }
        end
        %(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 #{size} #{size}" shape-rendering="crispEdges" role="img" ) +
          %(aria-label="QR code of the invite link"><rect width="#{size}" height="#{size}" fill="#fff"/>) +
          %(<path d="#{dark.join}" fill="#000"/></svg>)
      end

      # #svg, or nil for a text no QR code holds (over its capacity): the
      # caller shows the text without it, never loses it.
      def try_svg(text)
        svg(text)
      rescue RQRCodeCore::QRCodeRunTimeError, ArgumentError
        nil
      end

      # #lines, or [] for a text no QR code holds.
      def try_lines(text, **)
        lines(text, **)
      rescue RQRCodeCore::QRCodeRunTimeError, ArgumentError
        []
      end

      # Dark modules as true, the quiet zone around them.
      # Level L: the code is read off a screen, never damaged, and stays small.
      def matrix(text, quiet: QUIET)
        code = RQRCodeCore::QRCode.new(text, level: :l)
        size = code.module_count
        blank = Array.new(size + (2 * quiet), false)
        body = Array.new(size) { |r| Array.new(quiet, false) + Array.new(size) { |c| code.checked?(r, c) } + Array.new(quiet, false) }
        Array.new(quiet) { blank.dup } + body + Array.new(quiet) { blank.dup }
      end
    end
  end
end
