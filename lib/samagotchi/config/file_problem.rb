# frozen_string_literal: true

require "psych"

module Samagotchi
  module Config
    # Why config.yml gives no settings: it doesn't parse, its top level isn't
    # a mapping, or it can't be read. ConfigFile.problem answers one.
    #
    # +text+: what is wrong, to follow the file's name in a line for the user
    #   ("doesn't parse near line 12 (did not find expected key)")
    # +detail+: the error as it was raised (the log, RestartWatch)
    # +version+: the broken file's [mtime, size], to say it once per version
    # +kept+: whether the last good settings are used meanwhile
    class FileProblem < Data.define(:text, :detail, :version, :kept)
      def initialize(text:, detail:, version: nil, kept: false) = super

      NOT_A_MAPPING = new(text: "doesn't parse (its top level isn't a mapping of settings)", detail: "its top level isn't a mapping")

      # A value YAML reads as something chi's config doesn't take. Psych
      # names no line for these.
      UNQUOTED = { "Date" => "a date without quotes, like 2026-01-31; put it in quotes",
                   "Time" => "a time without quotes, like 2026-01-31 10:00:00; put it in quotes",
                   "Symbol" => "a word that starts with ':'; put it in quotes" }.freeze
      ALIAS = "a YAML alias, like *name; write the value out instead"

      BAD_TAG = "a value that doesn't fit its tag"

      # Notes the line of the last piece Psych read before it failed.
      class LastLine < Psych::Handler
        attr_reader :line

        def event_location(_start_line, _start_column, end_line, _end_column)
          @line = end_line + 1
        end
      end
      private_constant :LastLine

      class << self
        # @param error [StandardError] what reading or parsing the file raised
        # @param source [#call] → the file's text, for the line of a syntax error
        # @return [FileProblem]
        def of(error, source:)
          # An ArgumentError quotes the value (!!float secret), which may be a key.
          message = error.is_a?(ArgumentError) ? BAD_TAG : error.message.lines.first.to_s.strip[0, 200]
          detail = "#{error.class}: #{message}"
          new(text: text_of(error, source), detail: detail)
        end

        private

        def text_of(error, source)
          case error
          when SystemCallError then "can't be read (#{error.class.new.message})"
          when Psych::SyntaxError then "doesn't parse near line #{line_of(error, source)} (#{error.problem})"
          when Psych::BadAlias then "doesn't parse (#{ALIAS})"
          when Psych::DisallowedClass
            name = error.message[/\w+\z/]
            "doesn't parse (#{UNQUOTED.fetch(name) { "a value of type #{name}" }})"
          when ArgumentError then "doesn't parse (#{BAD_TAG})"
          else "doesn't parse (#{error.class})"
          end
        end

        # Psych's own line is where the piece it was reading starts: for a
        # wrong indentation that is the whole block's first line, for a bad
        # character always 1 (those are found again in the text), for a
        # bracket nobody closed the line after the last.
        def line_of(error, source)
          text = source.call
          line = if error.context.to_s.include?("parsing a block") then last_read_line(text)
                 elsif error.offset.to_i.positive? then text.b.byteslice(0, error.offset).count("\n") + 1
                 end
          [line || error.line, text.b.lines.size].min
        rescue SystemCallError
          error.line
        end

        def last_read_line(text)
          last = LastLine.new
          Psych::Parser.new(last).parse(text)
          nil
        rescue Psych::SyntaxError
          last.line
        end
      end
    end
  end
end
