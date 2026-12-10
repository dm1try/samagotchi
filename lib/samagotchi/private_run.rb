# frozen_string_literal: true

require_relative "background_thread"

module Samagotchi
  # One private command's run (chi.command private: true, docs/plugins.md):
  # the Bridge's held POST /command waits on it, the worker's thread
  # delivers the result. The asker stops waiting at WAIT seconds (504
  # command_timeout, its words .timeout_words); the handler is never killed
  # (it may hold a store's lock) and runs to its end, and its late answer is
  # dropped: #deliver says so, and the worker logs one line naming the
  # command only. MAX runs
  # at once in a session (Engine#spawn_private counts them); one more is
  # answered 409 private_busy. Its result never goes anywhere else: no
  # command_ran, no event, no log line with its words.
  class PrivateRun
    # How long the asker waits, in seconds.
    WAIT = 10.0
    # How many run at once in a session.
    MAX = 4

    # The end of every lost answer's words: what was lost, and what to do.
    LOST = "anything it would show only once (a link, a token) is lost. Check before you run it again."

    # What the asker reads when +name+ gave no answer within +wait+ seconds
    # (whole seconds, rounded up): it may still finish, but its answer (a
    # link or token shown once) is lost, so check before running it again.
    # The Bridge's 504 detail; a terminal prints it alone.
    def self.timeout_words(name, wait)
      "#{name} did not answer within #{wait.ceil} s. It may still finish, but its answer won't come here, and #{LOST}"
    end

    # What the asker reads when the worker left (an exit, a restart, a
    # crash) while +name+ ran: the held request ended with no reply, so it
    # may have run and its answer is lost (#timeout_words' end). chi web's
    # 503 not_live detail; a terminal prints it alone.
    def self.cut_words(name)
      "#{name} got no answer: the session's worker stopped while it ran. It may have run, and #{LOST}"
    end

    def initialize
      @mutex = Mutex.new
      @done = ConditionVariable.new
      @result = nil
      @given_up = false
    end

    # The result, or nil when none came within +timeout+ seconds: the asker
    # gives up, and a later #deliver is late.
    # @return [SessionCommands::Result, nil]
    def wait(timeout)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      @mutex.synchronize do
        while @result.nil?
          left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if left <= 0
            @given_up = true
            return nil
          end
          @done.wait(@mutex, left)
        end
        @result
      end
    end

    # @return [Boolean] whether the asker still waited (false: late)
    def deliver(result)
      @mutex.synchronize do
        return false if @given_up

        @result = result
        @done.broadcast
        true
      end
    end

    # Never the result (it may hold a one-time link).
    def inspect = "#<#{self.class.name}>"
    alias to_s inspect

    # A session's private runs (Engine#spawn_private): their own list and
    # count, apart from the anytime commands', under their own mutex.
    class Runs
      def initialize
        @mutex = Mutex.new
        @threads = []
        @count = 0
      end

      # Runs the block on its own thread unless +limit+ run already: counted
      # in now, out when the block ends, before +deliver+ gets its value.
      # @param deliver [#call] the block's value
      # @return [Thread, nil] nil when +limit+ run already
      def spawn(limit:, deliver:)
        taken = @mutex.synchronize do
          next false if @count >= limit

          @count += 1
        end
        return nil unless taken

        begin
          thread = BackgroundThread.start("private-command", area: :plugins, kind: :one_shot) do
            value = begin
              yield
            ensure
              @mutex.synchronize { @count -= 1 }
            end
            deliver.call(value)
          end
        rescue StandardError
          @mutex.synchronize { @count -= 1 }
          raise
        end
        @mutex.synchronize do
          @threads.select!(&:alive?)
          @threads << thread
        end
        thread
      end

      def count = @mutex.synchronize { @count }

      # @return [Array<Thread>] the ones started, for a join
      def threads = @mutex.synchronize { @threads.dup }
    end
  end
end
