# frozen_string_literal: true

require "json"
require_relative "atomic_file"
require_relative "session_field"
require_relative "log"

module Samagotchi
  # A session's conversation as its file holds it: how messages are written
  # to <id>.json and read back from it. Session (.load, #save, #to_h) and the
  # readers that parse a session file themselves (TurnExcerpts, SessionStats,
  # `chi bundle try`'s trace) go through it, so a change of where messages
  # live is a change here. A parsed file becomes a Session in one place,
  # Session.from_file (.load, .summary_from_file, MemoryUsage and the
  # report scripts, which parse the files themselves), which asks .of_file.
  #
  # Today the messages are inline: the file's "messages" key, an array of
  # string-keyed hashes, scrubbed to valid UTF-8 (#save's bytes are pinned
  # by spec/session_messages_spec.rb). In memory they have symbol keys
  # (.restore).
  module SessionMessages
    KEY = "messages"

    # The file's messages can't be read as written. A JSON::ParserError, so
    # every reader that counts a file that doesn't parse as unreadable (or
    # Session.load's "Session file corrupted") counts this alike.
    class Corrupt < JSON::ParserError; end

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

    # A Session's messages on disk: how its #save writes them and what it
    # wrote (or read) last. One per Session, used under its save lock;
    # .from_file makes the one of a session read from its file.
    class Store
      # The store of a session read from +path+ (parsed: +data+); +messages+
      # false: read without them (#left_out?), and never written.
      def self.from_file(data, path:, messages:)
        messages ? new(read: SessionMessages.of_file(data, path: path)) : new(left_out: true)
      end

      # @param read [Array, nil] the messages the file held (string keys)
      def initialize(read: nil, left_out: false)
        @read = read
        @left_out = left_out
        @save_shape = SaveShape.new(read: read)
      end

      # Read without its messages: #messages is not the conversation, so a
      # save would write [] over it (Session#save refuses).
      def left_out? = @left_out

      # The messages read, as a session holds them (symbol keys).
      def messages = SessionMessages.restore(@read)

      # Write +file+ (Session#to_h) as the session file at +path+, and log
      # its save-shape record. A +persisted+ session (read from its file or
      # saved once) whose file is gone was deleted: nothing is written, the
      # skip logged (save_skipped_deleted).
      # @return [Boolean] whether it wrote
      def write(path, file, sid:, persisted:)
        if persisted && !File.exist?(path)
          Log.warn(:worker, "save_skipped_deleted", sid: sid)
          return false
        end

        shape = @save_shape.measure(file[KEY])
        AtomicFile.write(path, "#{JSON.pretty_generate(file)}\n")
        @save_shape.saved(shape, sid: sid)
        true
      end
    end

    # The save-shape counter: how each Session#save's messages differ from
    # the ones the session last saved (or read from its file), as one
    # `save_shape` record in the debug log under the session's sid. It
    # measures what an append-only messages file would write, and writes
    # nothing itself:
    #
    #   shape=new      the session's first save (nothing saved before)
    #   shape=same     the messages saved are the ones saved last
    #   shape=append   only new messages at the end (added=)
    #   shape=head     the system head (index 0) changed, the rest kept, new
    #                  messages possibly added at the end (added=)
    #   shape=rewrite  a message before the end changed or went (at= the
    #                  first one; at=count is a cut of the tail)
    #
    # with saved= and count= (the message counts before and after) and ms=
    # (the counter's own time). A message is compared by a digest of its
    # JSON (the file form, SessionMessages.dump): an edit in place shows
    # whatever object it touched. One Session holds one, used under its
    # save lock.
    class SaveShape
      # The counter's records' level: info, the default log.level, so the
      # records are there to count without a debug log.
      LEVEL = :info

      Measure = Data.define(:digests, :fields)

      # @param read [Array, nil] the messages the session's file held when it
      #   was loaded (string keys, as parsed); nil for a session not read from
      #   a file. Digested at the first save, so a load that never saves pays
      #   nothing.
      def initialize(read: nil)
        @read = read
        @digests = nil
      end

      # How +dumped+ (the messages a save writes, file form) differs from
      # the last saved ones; nil when the records wouldn't be written.
      # @return [Measure, nil]
      def measure(dumped)
        return nil unless Log.level?(LEVEL)

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        before = saved_digests
        now = dumped.map { |message| digest(message) }
        fields = compare(before, now)
        fields[:ms] = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0
        Measure.new(digests: now, fields: fields)
      rescue StandardError # degrade-ok: a measurement, never in a save's way
        nil
      end

      # After the save wrote: log +measure+ and take its messages as the
      # saved ones.
      def saved(measure, sid:)
        return unless measure

        @digests = measure.digests
        @read = nil
        Log.log(LEVEL, :worker, "save_shape", sid: sid, **measure.fields)
      end

      private

      def saved_digests
        @digests ||= @read&.map { |message| digest(message) }
      end

      def digest(message) = JSON.generate(message).hash

      def compare(before, now)
        return { shape: "new", count: now.size } unless before

        common = [before.size, now.size].min
        at = (0...common).find { |index| before[index] != now[index] } || common
        added = now.size - before.size
        shape = if at == before.size
                  added.zero? ? { shape: "same" } : { shape: "append", added: added }
                elsif at.zero? && added >= 0 && before.drop(1) == now[1, before.size - 1]
                  { shape: "head", added: added }
                else
                  { shape: "rewrite", at: at }
                end
        shape.merge(saved: before.size, count: now.size)
      end
    end
  end
end
