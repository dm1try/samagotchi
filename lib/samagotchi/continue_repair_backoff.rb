# frozen_string_literal: true

require_relative "log"

module Samagotchi
  # How long a repair pass (SessionContinue.repair_interrupted) leaves an
  # intent alone after its repair failed on a system error (a full disk, a
  # permission): 60 s after the first failure, doubling to 600 s. In this
  # process's memory, keyed by the intent's path: a CLI run starts fresh,
  # chi web's hub (a pass each second) stops hammering. A skipped intent
  # costs no read. One continue_repair_deferred WARN per intent and error
  # class (DEBUG while it repeats); a success, or an intent gone from the
  # pass, forgets it.
  module ContinueRepairBackoff
    FIRST = 60
    CAP = 600

    Entry = Data.define(:at, :delay, :error)

    @entries = {}
    @mutex = Mutex.new
    @clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }

    class << self
      # Specs: a lambda returning seconds.
      attr_accessor :clock

      # @return [Boolean] whether +path+ waits out its backoff
      def waiting?(path)
        now = clock.call
        entry = @mutex.synchronize { @entries[path] }
        !entry.nil? && now < entry.at
      end

      # Record a failed repair and log it.
      # @return nil
      def failed(path, session_id, error)
        now = clock.call
        entry, logged = @mutex.synchronize do
          last = @entries[path]
          delay = last ? [last.delay * 2, CAP].min : FIRST
          @entries[path] = Entry.new(at: now + delay, delay: delay, error: error.class.name)
          [@entries[path], last&.error == error.class.name]
        end
        fields = { sid: session_id, error: entry.error, msg: error.message.to_s[0, 200], retry_in: entry.delay }
        logged ? Log.debug(:worker, "continue_repair_deferred", **fields) : Log.warn(:worker, "continue_repair_deferred", **fields)
        nil
      end

      # @return [String, nil] the error class +path+'s repair last failed on
      def error_of(path) = @mutex.synchronize { @entries[path]&.error }

      def succeeded(path)
        @mutex.synchronize { @entries.delete(path) } unless @entries.empty?
      end

      # Forget the intents under +state_dir+ that a pass no longer finds.
      def keep_only(paths, state_dir)
        return if @entries.empty?

        prefix = File.join(state_dir, "")
        @mutex.synchronize { @entries.delete_if { |path, _| path.start_with?(prefix) && !paths.include?(path) } }
      end

      def reset!
        @mutex.synchronize { @entries.clear }
        @clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      end
    end
  end
end
