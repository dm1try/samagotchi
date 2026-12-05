# frozen_string_literal: true

require "json"
require_relative "../log"

module Samagotchi
  module SessionMessages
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
