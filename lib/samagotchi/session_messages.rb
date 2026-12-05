# frozen_string_literal: true

require "json"
require_relative "session_field"

module Samagotchi
  # A session's conversation as its file holds it: how messages are written
  # to <id>.json and read back from it. Session (.load, #save, #to_h) and the
  # readers that parse a session file themselves (TurnExcerpts, SessionStats,
  # `chi bundle try`'s trace) go through it, so a change of where messages
  # live is a change here. One seam is left: Session.from_h takes the parsed
  # file's "messages" through its FIELDS row (.load, and MemoryUsage, which
  # parses the files itself and hands each to .from_h).
  #
  # Today the messages are inline: the file's "messages" key, an array of
  # string-keyed hashes, scrubbed to valid UTF-8 (#save's bytes are pinned
  # by spec/session_messages_spec.rb). In memory they have symbol keys
  # (.restore).
  module SessionMessages
    KEY = "messages"

    module_function

    # +messages+ (symbol or string keys) as the file has them: string keys
    # (top level; nested hashes keep theirs, JSON writes them alike), valid
    # UTF-8.
    # @return [Array<Hash>]
    def dump(messages) = SessionField.scrub_utf8(messages.map { |msg| SessionField.stringify_keys(msg) })

    # The file's messages as a session holds them (symbol keys).
    # @param raw [Array<Hash>, nil] as parsed (string keys)
    # @return [Array<Hash>]
    def restore(raw) = Array(raw).map { |msg| symbolize(msg) }

    # The saved messages of a session file already parsed (+data+, read from
    # +path+), as written: string keys. [] when +data+ holds none (or isn't a
    # session file's mapping). +path+ is where the file lies, for when the
    # messages don't sit inside it.
    # @return [Array] the entries as they are (callers keep their own Hash checks)
    def of_file(data, path:)
      raw = data.is_a?(Hash) ? data[KEY] : nil
      raw.is_a?(Array) ? raw : []
    end

    # The saved messages of the session file at +path+ (string keys).
    # @raise [JSON::ParserError, SystemCallError] as reading the file does
    def read(path) = of_file(JSON.parse(File.read(path)), path: path)

    # A message as the file has it, with symbol keys; so do a chat turn's
    # tool_calls ({id:, name:, arguments:}; the arguments keep the model's
    # string keys) and image refs ({file:, mime:, width:, …}).
    def symbolize(hash)
      message = hash.each_with_object({}) { |(k, v), h| h[k.to_sym] = v }
      %i[tool_calls images].each do |key|
        next unless message[key].is_a?(Array)

        message[key] = message[key].map do |entry|
          entry.is_a?(Hash) ? entry.each_with_object({}) { |(k, v), h| h[k.to_sym] = v } : entry
        end
      end
      symbolize_empty_answer(message)
    end

    # An empty-answer note's marker (TurnNote.empty), its steps and its
    # refusal, as they were saved.
    def symbolize_empty_answer(message)
      marker = message[:empty_answer]
      return message unless marker.is_a?(Hash)

      marker = marker.transform_keys(&:to_sym)
      marker[:steps] = marker[:steps].map { |step| step.is_a?(Hash) ? step.transform_keys(&:to_sym) : step } if marker[:steps].is_a?(Array)
      marker[:refusal] = marker[:refusal].transform_keys(&:to_sym) if marker[:refusal].is_a?(Hash)
      message.merge(empty_answer: marker)
    end
    private_class_method :symbolize_empty_answer
  end
end
